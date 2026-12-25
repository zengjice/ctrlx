# SwiftTerm iOS Scrolling Architecture

This document details how SwiftTerm's `TerminalView` handles scrolling on iOS, the limitations discovered, and how Ctrlx works around them.

> **Dependency**: the Ctrlx fork is pinned in `CtrlxPackage/Package.swift`.
> Changing the sibling SwiftTerm worktree alone does not change that dependency.
> During local fork development, a temporary `../SwiftTerm` workspace reference
> overrides the remote package. Before committing/releasing Ctrlx, publish the
> fork revision, update the pin, and remove that local override.

## Overview

SwiftTerm's iOS `TerminalView` is a `UIScrollView` subclass that handles terminal rendering and scrollback navigation. Ctrlx wraps it in an additional scroll view to support wide terminals (horizontal scrolling), creating a nested scroll view architecture.

## CoreGraphics layout reuse and device build configuration (September 30, 2026)

iOS now shares the Mac CoreGraphics line-layout cache. Unchanged lines reuse
their attributed segments, `CTLine`s and glyph runs, including lines moved by
a restricted scroll region. Identity, mutation generation and column count
validate each entry; row-dependent Kitty placeholders are rebuilt after moving.
UIKit retains only the rows covered by its actual `contentOffset`/bounds,
including a partially visible last row, rather than all scrollback history.

Font, palette, foreground/background, bright-color, block-glyph and link-mode
changes invalidate layout. Selection and dynamic link highlighting bypass it.
DEC 2026 presentation, backing scale, caret, input/IME, scroll distances,
Host-owned grid geometry, feed batching and transport are unchanged.

`scripts/package-local-ios.sh` now defaults to **Release**, matching the
optimized Mac build instead of installing a Debug/`-Onone` terminal renderer.
For a same-source comparison, use `--configuration Debug`; its app lives under
`Debug-iphoneos` and its `CtrlX-<version>-Debug.ipa` does not overwrite Release.
Both configurations retain the same local-device signing and verification.

Native cache/pixel regression tests prove reuse and correct invalidation, not
iPhone FPS. Device acceptance should compare the same Host/session, font/grid,
network and scroll gestures in Release and Debug. Profile the Release app's
main-thread/CoreText work before changing dirty rectangles or feed budgets.
No pixel-smooth or measured 60-fps claim is implied.

Validation: SwiftTerm `157d01c185a82b0df7dec97123fbe3bded1bde4c` was
published and resolved by both CtrlX dependency managers, with no other pin
changes or local workspace override. All 524 Swift Testing and 85 XCTest
tests passed, including native cache/pixel, synchronized-presentation and Mac
first-frame/scale regressions. The UIKit library and shared/iOS-only cache test
sources compiled against the device SDK; this does not execute UIKit tests.
Eight offline packaging tests, shell syntax and brand/technical boundaries
passed. The workspace iOS Release app build passed and its SwiftTerm invocation
used `-O`. Logs: `/tmp/ctrlx-ios-cache-{swiftterm-full,swiftterm-ios-build,test-typecheck,release-build}.log`.
No app installation, signed IPA verification or iPhone profiling was performed.

## Current viewport contract (September 2026)

- The inner terminal has the Host's exact row/column pixel dimensions. A passive
  canvas, not the terminal grid, expands to fill a larger phone viewport; the
  terminal is bottom-aligned inside it. The outer scroll view handles overflow.
- Terminal bytes and grid dimensions are applied in wire order. Auto Layout may
  update the native frame later. SwiftTerm must synchronize `contentSize` and
  `contentOffset` after that frame/inset change even if the grid already matches.
- `scroll(toPosition: 1)` targets the live screen's first row, not the current
  cursor row. A repeated request must synchronize pixels even when the logical
  display row is unchanged.
- Initial presentation waits for a native window and usable bounds. Input
  responder changes run separately, outside SwiftUI's synchronous update;
  the bottom anchor follows the resulting accessory/safe-area changes. Later
  reset/resize uses native viewport synchronization; neither path depends on
  another output byte.
- A layout update preserves deliberate history scrolling, fractional offsets,
  active dragging, history momentum and selection. It must not force the inner
  terminal to the bottom on every feed or layout.

### Window swipe navigation

In a session's active Terminal or Agent pane, a one-finger swipe to the left selects
the next terminal Window in picker order; a swipe to the right selects the previous
Window. Neither end wraps. The
native viewport uses a one-finger directional pan, rather than a discrete swipe
competing simultaneously with the nested scroll views. Both scroll-view pans and
the TUI wheel pan wait only for the direction decision: vertical/diagonal drags
fail Window navigation at recognition start and retain their existing scrolling
path. A predominantly horizontal drag switches once on release after 64 points;
short, cancelled or reversed drags do not switch. The leftmost 32 points of the screen
remain reserved for system Back; iOS 26's content-area Back waits for the Window
swipe, without changing the leading-edge recognizer. Selection disables switching.
Wide content scrolls normally until the corresponding edge: right drags can
navigate only at the left edge, and left drags only at the right edge (including
adjusted content insets). Reaching an edge mid-drag does not switch a Window.
In Agent Chat the active pane applies the same direction and distance rules to
the conversation. A horizontal drag in a wide code block or table stays with
WebKit. Text selection, the composer, question forms and attachment controls
keep their own gestures. Only the visible mode handles the drag.
Keyboard controls and Files/browser/simulator content are not Window-swipe targets.

While the visible screen's active pane is in Agent Chat, SwiftUI's
`defersSystemGestures(on: .bottom)` requests bottom-edge protection. An initial
upward edge swipe activates the Home indicator; a subsequent swipe leaves the app.
iOS controls the gesture's recognition area; this does not change its height or
the bottom safe-area inset. Terminal mode and other resource tabs use the default
system gesture behavior, and the request is cleared when the screen disappears.
The active pane must also belong to the currently visible window. A disconnected
Host or a missing pane cancels protection even if the saved Chat selection remains;
restoring that pane on reconnect enables it again.

For pane-linked content, the top title button provides a separate horizontal swipe:
64 points on release selects the adjacent child as shown in Tabs, and either
outer boundary of a source group returns to its exact pane. Children moved to a
manual group follow the order shown in that group. Tapping the title still opens Tabs.
This leaves webpage scrolling and Simulator touch input unchanged. Selection reuses
the window picker path (including cancelling pending creation/fit); no terminal
resizing, extra stream subscription, Host or Relay change is introduced.
While the Tabs sheet is open, the underlying terminal stays top-aligned and
uses at most its height from before presentation. This keeps the terminal text
in place when the keyboard closes and the available height increases.
Pending Fit requests wait for fresh pane measurements after that limit is
released, including when the new measurements round to the previous grid.
Agent completions stay unread while Tabs, file previews, link menus, the camera,
or an attachment picker cover the terminal. This also applies to window action
alerts and terminal or attachment input errors. Completions stay unread while
captured or selected images are prepared and reviewed, or while a link opens in
Files or on the Host.
Refreshing SwiftUI callbacks does not reset a running recognizer or change its
captured action; disabling the gesture drops that action. Package tests cover
direction, distance and both list boundaries; UIKit regression sources cover
callback/cancellation, horizontal edges and Back priority. Device-SDK compilation
alone does not prove touch arbitration. Physical iPhone diagnostics confirmed
that the reported no-op drags reached the recognizer with negative x translation,
but the previous right-only direction check rejected them; an arbitration failure
was not established. The user chose the bidirectional mapping above. Temporary
gesture logging has been removed. The user subsequently confirmed that Window
swipe navigation works on the physical iPhone.
Validation: 15 focused package tests passed; the signed iOS Release build and
UIKit test-source device-SDK typecheck passed. UIKit tests were not executed on
a Simulator or in a device test runner. Brand/technical boundary checks and
`git diff --check` passed. Device test build: `20261011-083542` (3.0.56 (1));
the version label is unchanged from the release, but this build includes the
bidirectional fix.

### Quiet Shell first-screen positioning (October 9, 2026)

The outer viewport follows the live cursor in the normal screen, rather than
always showing the bottom of the Host grid. A tall, quiet Terminal can have its
Shell prompt on row one with only blank rows below it; bottom anchoring hid that
prompt until a downward drag. Cursor placement uses SwiftTerm's public live-tail
position and native coordinate conversion, including scrollback and the passive
canvas. Alternate-screen apps retain bottom anchoring. Deliberate outer or inner
history scrolling is not overridden, and the Host grid is not changed to reveal
the cursor.

Fit capacity now comes from the native viewport after deferred input focus and
keyboard/accessory presentation. Measurement excludes adjusted insets and any
intersecting keyboard guide; keyboard transitions invalidate queued measurements.
Publishing is deferred out of native layout and deduplicated by grid size. The
existing creation-scoped, one-shot fit and its cancellation rules are unchanged;
there is no timer, output replay, repeated automatic fit or Host/Relay change.

Regression coverage includes quiet 57-row grids, reduced viewports, insets,
manual scrolling and the fullscreen fallback, plus final-measurement-only fit.
UIKit regressions additionally cover first-frame placement, native coordinate
conversion, selection and measurement gating. The package scheme has no iOS test
action, so UIKit execution and keyboard/first-frame acceptance still require an
iPhone test; a successful device-SDK compile does not prove those effects.
Validation: 65 focused package tests passed; the iOS Release app build and the
five UIKit test sources passed device-SDK typechecking. Typechecking used the
Release module with test-only access-check bypass, not a runnable test bundle.
Brand/technical boundary checks and `git diff --check` passed. Logs:
`/tmp/ctrlx-ios-viewport-{unit,build,typecheck}.log`. No installation was performed.

### Selection handle menu stability (December 20, 2026)

Dragging a selection handle after double-tap/triple-tap now keeps the context
menu stable on release instead of flashing and dismissing:

- **SwiftTerm (`d8b86fe`)**: `panSelectionGesture` is exposed (`public private(set)`)
  and assigned before `addGestureRecognizer` so hosts match it by identity.
  SwiftTerm's single-, double-, and triple-tap recognizers require
  `panSelectionGesture` to fail, while `longPressGesture` stays independent
  outside handles and is rejected in `gestureRecognizerShouldBegin` when
  holding directly on a selection handle (so pausing before dragging never
  blocks the handle pan). `panSelectionHandler` hides any existing menu on
  `.began` and defers post-drag menu presentation to a generation-guarded
  main-queue turn on `.ended`, dropping stale requests if selection clears, a
  new drag starts, or the view closes/detaches. All menu dismissal uses
  `UIMenuController.shared.hideMenu(from: self)` so closing a sibling split
  pane cannot hide another pane's active menu.
  `makeContextMenuRegionForSelection()` normalizes reversed/zero-width ranges,
  anchors multiline rects at column 0, and clips to `visibleSelectionViewport()`.
- **CtrlX (`InteractiveTerminalView`, `BottomAnchoredTerminalScrollView`)**:
  `addGestureRecognizer` matches `panSelectionGesture` by identity and makes
  both `mouseModePanGesture` and `contentTapGesture` require it to fail.
  `gestureRecognizer(_:shouldRecognizeSimultaneouslyWith:)` returns `false` for
  `panSelectionGesture` (keeping `TerminalSelectionNavigationGuard` working via
  its `canBePrevented -> false` override), and `urlLongPressGesture` is gated
  out while `selectionActive`. `BottomAnchoredTerminalScrollView` skips
  `anchorToBottomIfNeeded()` during active selection and syncs `anchorPolicy`
  when SwiftTerm's edge auto-scroll moves it programmatically via
  `setContentOffset(_:animated:)`.

Validation: SwiftTerm selection tests (15 XCTest, 45 Swift Testing), SwiftTerm
iOS device-SDK compile + `IOSSelectionTapTests.swift` typecheck, 60 CtrlX
focused package tests (8 suites), CtrlX `Debug` iOS device-SDK build, and
device-SDK typecheck of six UIKit test sources passed. Real-touch menu
presentation/dismissal timing on a physical iPhone requires manual acceptance.

See `terminal-rendering-investigation.md` for the reproduced 5-row drift and the
iOS-only regression suite. The sections below retain historical implementation
examples; old minimum-terminal-height constraints, scroll-blocking flags and
fixed-delay presentation snippets are **not** the current implementation.

## Terminal fit and clipboard paste

The top-right toolbar provides **Fit Terminal to Screen** alongside the other
session controls. Image input lives in the bottom **+ / Attachments** menu. Fit measures each
terminal's available viewport using its actual font cell size, excluding
telemetry and controls, then combines the pane layout into one window grid.
Each split is constrained by its smallest proportional child capacity, not a
sum that assumes tmux will distribute those measured sizes automatically.
`ResizeTmuxPane(userInitiated: true)` targets the stable tmux window ID. This
changes the Host and every Viewer; passive rotation, keyboard presentation and
layout changes only update the available capacity and never automatically resize.
The inner terminal continues to use the Host's authoritative dimensions.
The Host snapshots the current layout, scales each split proportionally (with
at least two rows/columns per leaf), and applies the resized grid and layout in
one tmux command queue. An impossible target fails before changing the window.
The Viewer enables Fit only when the Host advertises `supportsTerminalFit`.

Entering an existing session or explicitly returning to a terminal tab fits the
selected window once, including window-picker selection and horizontal swipes.
This also applies to Mac local and remote tabs, including keyboard navigation and
right-column tab selection. Returning from background to foreground on iOS also
fits the displayed terminal once; a temporary inactive phase, such as opening
Control Center, does not create a request. On Mac this follows the owning window's
activation, including detached windows; inactive windows cannot dispatch automatic Fit.
The focused terminal is preferred when the Mac window shows two terminal columns.
Automatic Fit waits for a usable viewport (and on Mac the restored workbench
layout), targets the stable window ID, and is consumed before dispatch even if
the command fails. Each ready request is sent once, even when the client's cached
layout matches the measured grid: another client may have resized tmux before a
fresh snapshot arrives. The Host reads the live tmux layout and skips resize/layout
commands only if its current grid matches.
File/browser views, passive Host selection changes and geometry updates cannot
arm Fit. A pending request survives a disconnect and waits for the connection,
`supportsTerminalFit` capability and viewport to be ready. Switching tabs replaces
the pending target; leaving the page or manually fitting cancels it. Completed or
failed requests are not retried by reconnecting. Hosts without `supportsTerminalFit`
retain their dimensions.

Explicitly hiding the keyboard by tapping an empty terminal input area on iOS
also fits the current window once. The native terminal waits for UIKit's keyboard
frame-change completion with hidden input applied, discards queued pre-animation
measurements, then publishes a fresh usable viewport before requesting Fit.
Reopening the keyboard, suspending the input or leaving the page cancels the
dismissal intent; a late callback cannot fit a different pane/window.
The parent Fit queue retains the hidden-keyboard requirement after this handoff.
Reopening or suspending terminal input cancels that queued request even while an
earlier resize awaits its Host reply. Admission, cancellation and dispatch use the
same input-presentation eligibility: active, unsuspended input with a hidden terminal
keyboard. Custom-button/phrase editors therefore cancel it without changing the
terminal's keyboard intent; closing an editor does not re-arm it. Browsing an action
panel without editing retains input and the pending request. The parent consumes
the current pane's actual child input state, including private copy and link sheets,
instead of reconstructing those presentation flags. Opening either sheet reports
disabled input synchronously before UIKit resigns focus. Unknown/unmounted input
is unavailable; a sibling pane's report cannot cancel the active pane's request.
Link input remains disabled through the sheet's dismissal animation, and closing
either sheet never re-arms a canceled Fit. This cancellation
does not discard an ordinary tab-entry or foreground Fit.
This uses the existing one-shot Fit and capability
checks, without a fixed delay or repeated resizing on geometry changes.

Validation (2026-11-04, working tree based on `bb2e30a1`): 91 focused tests for
keyboard dismissal/cancellation after handoff, child input reporting, copy/link
presentation, input presentation/focus, tab Fit, viewport sizing, tap routing and
quick-action editor suspension passed via
`scripts/unit-tests.sh`.
The Debug iOS device-SDK build passed;
the new dismissal and existing viewport/touch/theme UIKit test sources passed
device-SDK typechecking but were not executed. Physical third-party keyboard
acceptance remains pending.

On Mac and iOS, explicitly closing a selected Host browser fits the terminal revealed
by the resulting browser-catalog update. The close intent is consumed once,
regardless of command-reply ordering. Passive catalog removals, failed closes,
and a close that finishes after selecting another tab do not grant a new Fit.

New sessions created on iOS default to automatic sizing. They start at 120 × 40
and reuse the same Fit measurement once the new terminal has a usable viewport
and font cell size. Only the exact pane returned by creation is eligible for
this creation-scoped request. The first entry uses that request instead of an
additional tab-entry fit, including when fixed creation sizing is selected. The session
list owns the one-shot request and consumes it before sending, even if the
command fails. Before measurement, leaving the page, disconnecting, manually
fitting, switching windows or splitting cancels it. There is no fixed delay,
rendering gate, repeated fitting on rotation/keyboard changes or Relay change.
Unsupported Hosts keep 120 × 40. Settings → New Session Defaults can disable automatic
sizing and retain explicit rows/columns; migration preserves legacy customized
fixed sizes and enables automatic sizing for the old 120 × 40 default.

The creation reply is retained before requesting a snapshot. A targeted state
arrival drives navigation whether it precedes or follows that reply; sending
`requestSessionState` is not treated as waiting for a response. The returned
Host/pane identity and captured sizing preference survive a late snapshot.
Navigation is consumed once, before entering the session. Opening another
session, Settings or another creation picker, leaving the list, dismissing the
picker before the reply, or losing the Host connection cancels pending routing;
an old reply cannot restore it. No snapshot polling or fixed sleep is added.

Fork (both directory modes), New Terminal and New Agent windows reuse this
creation reconciliation and the captured automatic-sizing preference. The fit
is armed only after selecting the exact returned pane, never while the source
window is still displayed. Agent/Fork sheets must be dismissed before measuring
for dispatch. Each new window is fitted once using its stable window ID; the
source window is not resized. Manual window selection, Fit, split, disconnect
and page exit cancel pending selection and fitting, including delayed replies.
With automatic sizing disabled, the Host's new-window dimensions are preserved
on creation; a later explicit return to that tab fits it normally.

The iOS terminal's system Paste action also accepts clipboard images. It captures
the image when Paste is selected and opens the same preview/confirmation flow as
the toolbar's Paste Image action. An image takes priority over any accompanying
text representation; plain text retains its normal paste path. Confirming sends
the image to the pane captured at paste time through `SendDroppedFiles`, without
an extra Enter. Clipboard content is read only after an explicit Paste action;
an unreadable image uses the existing image-input error presentation.

For text, the iOS system Paste action sends one `PasteTerminalText` operation, not
`TmuxKey.from(bytes:)`. Both Viewer and Host serialize it with keyboard input.
The Host loads a unique tmux buffer and uses `paste-buffer -p -r -d`: tmux checks
the receiving app's bracketed-paste flag; LF, CRLF, Unicode and trailing line
breaks remain intact. No extra Enter is appended. Subsequent typing and Send
wait for paste acknowledgement in the same FIFO. Input-revision guards update
immediately when input is queued; input is not parsed to infer Agent activity. Ordinary typing, Send, selection and file-drop
pastes retain their existing paths.

Clipboard text is limited to 64 KiB of UTF-8 to fit the encrypted relay frame.
The Host rejects embedded bracketed-paste terminators, reports errors without
retrying as keystrokes, and does not log clipboard contents. A receiving app
without bracketed-paste support keeps its own normal multiline input semantics;
CtrlX does not flatten its text. Both iOS and the Host Mac need this command
support; the content-blind Relay needs no deployment.
`supportsTerminalPaste` is an optional Host snapshot capability. Missing or
false means paste fails immediately with a Host-update hint, before creating
a response waiter or sending the unknown command. Later keys continue normally;
there is no multiline-keystroke fallback. Ordinary viewing/typing still works
with older Hosts. Both capabilities reset on disconnect or a new handshake.

Regression coverage includes whole-window sizing, wire round trips, Viewer and
Host input FIFO (real encrypted WebSockets), and byte-exact isolated tmux probes
with bracketed mode on/off. UIKit menu and keyboard behavior still require
iPhone acceptance after installation.
Real tmux Fit tests cover unequal horizontal/vertical and nested splits,
reordered pane identities, shrink/grow/repeat operations and rejected tiny grids.
Encrypted transport tests cover absent/false capabilities, input after a rejected
paste, later capability offers and clearing them on disconnect.
Prompt-accumulator regressions cover delayed paste acknowledgement followed by
Enter, rejected paste with/without an existing draft, coalesced edit ordering,
slash-command resets and cancelled sends.

## Application-owned fullscreen scrolling (September 29, 2026)

Mouse-mode pans send SGR wheel input to the Host app instead of scrolling the
inner terminal's local history. For known Codex panes in the alternate screen,
each wheel event moves three transcript rows in Codex 0.158.0, so a precise drag
crosses three cell heights per event. This shares `TerminalMouseScroll` with
both Mac display paths; ordinary terminals and other agents are unchanged.
The source is pane `agentSession.pluginID`, not displayed text or a launch flag.

Codex pans keep the initial touch coordinates while the finger moves, preventing
the fixed composer from swallowing later wheel input. The `.ended` translation
is consumed as well. Release starts short, capped momentum via a weak-target
`CADisplayLink` in common run-loop modes. `TerminalScrollDeceleration` integrates
the native fast decay rate by elapsed time and cancels after a stalled clock;
there is no backlog of synthetic intermediate images or terminal frames.
Mac keeps AppKit's existing momentum, without adding another coast.

New touches stop momentum before gesture recognition. Keyboard/toolbar input,
selection, inactive input, changed agent/mouse/alternate modes, view detach and
teardown cancel it; background ticks do not send events. Horizontal scrolling,
native single-tap cursor routing, multi-tap copy/selection, and inline scrollback
retain their owners. The existing input FIFO is still the only send queue.

This improves distance and fling handling, but SGR has no fractional-distance
field and Codex still steps three rows. No claim of pixel-smooth or measured
60-fps remote scrolling follows from these changes. iPhone subjective acceptance
is required in addition to the pure motion tests, Mac native tests and iOS test
compilation. See `terminal-rendering-investigation.md` for evidence and rollout.

## Deferred input focus (multi-pane hang)

Four iPhone Air watchdog reports on September 13, 2026 showed the same cycle:
`updateUIView → updateInput → become/resignFirstResponder → _UIHostingView
responderNode → AttributeGraph::print_cycle`. Switching between pane proxies
synchronously during SwiftUI's graph update prevented the main thread from
returning, including when the app tried to exit. This was a focus-reentrancy
bug, not a relay timeout or terminal-history replay stall.

`InteractiveTerminalView` now owns one `TerminalInputFocusUpdates` instance:

- `updateInput` immediately gates input but only records responder intent.
  A cancellable MainActor task suspends before applying the latest request.
- Mounting uses the same scheduler. Detached views cancel pending work;
  reattachment reapplies the latest state, even if its values are unchanged.
- `dismantleUIView` permanently invalidates the old view's pending requests.
  Failed focus acquisition is not marked applied and does not retry in a loop.
- Inactive terminals drop input from a still-focused proxy/accessory during
  the deferred handoff. No rendering, selection, IME-document, wire protocol,
  Mac, Relay, or SwiftTerm changes are needed for this fix.

Platform-independent scheduler tests cover deferral, coalescing, cancellation,
reattachment, teardown, failed acquisition, multi-pane handoff and the copy
page. Native selection/shortcut fixtures await the actual focus task. Device
acceptance must exercise entering 2+ panes, rapid pane/window changes, keyboard
show/hide, the copy page and exit/re-entry; check for new AttributeGraph cycles.

## Input toolbar layout

The bottom input toolbar always shows the complete control row. Its first
control is **+ / Attachments**, opening Photo Library, image files, Camera and
Paste Image with the same preview and captured-pane upload flow. In **Photo
Library…**, tap a thumbnail for full-bleed dark preview with horizontal swipe
browsing, pinch or double-tap zoom, numbered multi-select, and direct **Add**
without returning to the grid. Voice input
lives in this row, and tapping an empty terminal input area toggles the software
keyboard through the existing tap routing. The native shortcut accessory keeps
its keyboard switch. There is no **Top Right** mode or **Button Position** setting;
previously stored position preferences are ignored. The keyboard-on-entry
setting is unchanged.

The first-row input controls and SwiftTerm's second-row shortcut accessory share
the 32-point `TerminalInputControlMetrics.buttonHeight`. Voice is microphone-only
in the first row, using tap-to-toggle dictation and its accessibility label. Esc is
immediately before Send and sends one `.escape` through the normal toolbar queue;
it does not auto-repeat. The accessory hides Esc, horizontal arrows (already
present in the first row) and optional function keys,
then distributes its remaining controls across the available width. This is a
presentation configuration only: Ctrl/modifier handling, up/down auto-repeat,
keyboard switching and the input proxy keep their existing paths.
The hand/touch toggle is hidden in CtrlX, and the remaining nine keys share the
available width without inserting a replacement. **More → Touch Mode** retains
**Select Text** (default) and **Send Mouse Events** for the focused pane. The
choice is local to this Viewer/session screen and independent for each pane;
closed panes are removed. It controls SwiftTerm's multi-tap mouse reporting,
while CtrlX's single-tap, link and scroll routing remains unchanged.
SwiftTerm's `showsEscapeKey` and `showsTouchToggle` default to `true`; only CtrlX
opts out, so other consumers retain their existing keyboard. Layout tests cover
both configurations.

The extended keyboard (the rightmost keyboard toggle, with Home/End and function
keys) has a separate six-button row: `⇧←`, `⇧→`, `⇧↑`, `⇧↓`, `⇧Tab`, `⇧Enter`.
Each sends one complete chord immediately; there is no sticky Shift state and no
appended Return. The two always-visible toolbar rows are unchanged. Its minimum
height is 196 points to fit four rows without shrinking the key height below 36
points. Shift arrows use `CSI 1;2 D/C/A/B` even in application cursor mode;
Shift-Tab uses `CSI Z`, and Shift-Enter uses `CSI 13;2u`. They go through the
existing SwiftTerm delegate → `TmuxKey.from` → pane input queue, including input
enablement and IME preparation. No agent detection or relay protocol change is
involved; the existing Mac modified-key handling is reused.

### Tap-to-toggle voice input

The iOS voice control is a native SwiftUI `Button`, not a zero-distance
drag gesture. One tap starts dictation; the microphone turns red when recording.
A second tap finishes recognition/correction; it never sends Return. `Send`
remains a separate explicit action. A tap while preparing cancels preparation;
finalization disables repeat taps until the result is ready. Touch and VoiceOver
use the same action, and context/draft preparation happens only on start.

Terminal voice controls share `TerminalVoiceInputSession` with Mac. Live text stays
in a compact in-page strip (stage, two lines of recent text, and a cancel icon);
only the finalized result is enqueued once, without Return or backspace. The
microphone is the sole start/stop control. The preview overlay does not change
terminal size or first responder. Toolbar/hardware Escape cancels a recording
before sending any terminal keys; when idle it retains normal terminal behavior.
Each recording captures Host/pane and local input revision. Switching targets,
typing (including starting IME composition), disconnecting, leaving the view/app,
or opening the toolbar's phrase/command panel cancels it without modifying earlier
input. Modern speech startup checks cancellation
after async preparation, and late callbacks are checked against the current
session. A cancelled session that never activated audio cannot deactivate a new
one. Recognition, context extraction, correction and provider settings now live
in `CtrlxCommon` and are also used by Mac, including the preview and insertion guard.
Native reply editors provide their actual bound draft as read-only context; the
terminal's UIKit shadow document is never treated as the Agent's complete draft.
See [shared voice behavior](terminal-quick-actions.md#context-aware-voice-input).
`VoiceInputPhaseTests` covers tap routing, accessibility,
and native-draft append behavior. `VoiceInputDeliveryTests` covers one-shot delivery,
context provenance and late results; device audio remains a manual check.

### Custom quick phrases

The first row's speech-bubble button opens **Quick Phrases**, a medium/large
sheet with the same adaptive bordered-button grid as `/`. The entry is always
available, including ordinary shell windows, unsupported agents, and offline
panes. **Add Phrase** saves literal single-line text locally, without sending it;
the library is shared across hosts, sessions, and panes through `IOSSettings`'s
`QuickPhraseStore`, persisted with `PreferencesService` under
`terminalQuickPhrases.v1`. Long-press a phrase to delete it. Blank, duplicate and
embedded-control-character entries are rejected. Unreadable stored data is
reported and preserved rather than overwritten.

Tapping a phrase immediately queues `[.text(phrase), .delay(200), .enter]` to the
selected pane and closes the panel. It does not clear existing terminal input.
The same toolbar FIFO and cursor-navigation cancellation are used; unlike slash
commands, ordinary phrases participate in the existing prompt-monitoring path.
The final send rechecks the captured host/pane/local input revision, saved phrase,
connection, stream readiness, pending blocking form, and external editor state.
Only sending is disabled while unavailable; browsing and adding remain usable.
No supported-agent catalog is required. Changing target or local input dismisses
the old panel, and advancing the revision rejects duplicate stale submissions.

While the panel/editor is presented, both standalone and tiled terminal views
suspend native input through the existing presentation policy. Keyboard intent is
preserved and restored on dismissal; the terminal must not reclaim first
responder while a phrase is being edited. The first-row controls can scroll
horizontally on narrow screens, with **Send** always pinned at the right.
This feature needs only an iOS update, not a host, relay, or SwiftTerm update.
`QuickPhraseTests` covers persistence, validation, ordinary panes, availability,
stale/deleted requests, and exact one-tap key batches.

### Agent command panel

The first row's `/` button opens a native sheet for the selected **host + pane +
plugin**, not the session title. The adaptive button grid shows only command
names (such as `/model`), without descriptions or section headers. It adapts to
width and Dynamic Type, scrolls when needed, and can expand from medium to large.
Codex retains these 19 commands in order (no submenu or extra confirmation):

- Common: `/model`, `/status`, `/usage`.
- Session and context: `/plan`, `/compact`, `/resume`, `/fork`, `/rename`, `/agent`.
- Inspection and review: `/diff`, `/review`, `/ps`.
- Tools and settings: `/permissions`, `/skills`, `/mcp`, `/plugins`, `/theme`,
  `/statusline`, `/debug-config`.

Claude Code retains only `/model`, `/status` and `/usage`; unknown plugins have
no fallback commands. The flat catalog is also the submission allowlist, so
Codex-only commands cannot leak into another agent's panel or send path.
These are documented commands, not live discovery of every remote version's
capabilities (checked 2026-09-12; local Codex CLI 0.153.4;
[Codex reference](https://learn.chatgpt.com/docs/developer-commands?surface=cli),
[Claude Code reference](https://code.claude.com/docs/en/commands)).
The remote CLI remains responsible for its own pickers and command support.
Commands that reset/delete sessions, exit/logout, stop background work or need
inline arguments are excluded, as are account/feature-gated toggles such as
`/fast`. `/compact` intentionally summarizes context.

Selecting a command submits immediately and closes the panel, without a
confirmation dialog or a second Send tap. Closing or swiping down sends nothing.
The `/` entry is enabled whenever the selected pane has a supported agent,
independently of whether it can currently receive input. While disconnected,
unready, awaiting a response/approval or in an external editor, the panel stays
browsable, explains the block, and disables only command submission. Working
agents are not blocked: the remote agent decides which commands it accepts
mid-turn. Availability updates in an open panel follow the live context and
recover automatically; the captured host/pane/plugin and local input revision
must still match. Atomic-reset state is observable so readiness refreshes even
when the stream stays `.streaming` throughout the reset.
Use it in the agent's empty normal composer. Neither terminal
pixels nor the native keyboard's shadow text is an authoritative draft model,
so the panel never clears text, injects Ctrl+C, or guesses emptiness from a
placeholder. Local keyboard/voice input and changes in target close the captured
panel and invalidate stale actions. The final send revalidates connection,
readiness, blocking forms and editor state before enqueueing any keys.

Selection immediately queues `[.text(command), .delay(200), .enter]` through the
existing FIFO toolbar key queue. The host separates literal text from Return by
200 ms, matching the reply composer's submission pattern so rapid-input/paste
detection does not turn Return into a newline. Keeping the delay in the existing
key protocol prevents network batching from removing this boundary. The command
cancels pending cursor correction like other toolbar keys.
It does not arm the background prompt monitor. The button retains the 32-point
minimum control height. All built-in first-row controls share a 44-point width
at the default text size, scaling together with Dynamic Type; only custom buttons
size to their labels. Send always shows `Send` and stays pinned outside the
horizontal scroll area. The first row keeps its 4-point gaps.
No terminal renderer, SwiftTerm gesture, wire protocol or host change is needed.

Coverage: `AgentCommandMenuTests` checks catalog isolation, unique command IDs,
captured panel identity, browsing while blocked, live availability recovery,
working-agent submission, excluded commands, gating, immediate submission, exact key batches and
target/input invalidation for all 19 commands. `KeystrokeDebouncerTests` checks
immediate dispatch, FIFO ordering and preservation of the host-side delay and
Return. On a device, check dismissing the panel with a multiline draft, one-tap
command execution with an empty composer, switching split panes, dictation
finishing while the panel is open, and
the unchanged keyboard/selection/cursor controls on narrow screens.

## Native keyboard text and caret synchronization

While the software keyboard is requested and its native input proxy owns focus,
iOS presents a steady, two-point insertion bar in the app's tint color. The bar
marks the left edge of the current terminal cell, including a full-width Chinese
character, rather than covering the character with a block. Hiding the keyboard,
losing input focus or disabling input restores the terminal's cursor style and
color. The proxy keeps focus for accessory keys when the keyboard is hidden;
that alone does not enable the insertion bar.

This is local presentation: before parsing each output chunk, the saved Host
cursor style and color are restored, then the bar is reapplied if editing is
still active. Consequently new Host style/color requests survive keyboard
dismissal, and cursor visibility, synchronized output, text and input bytes
remain under the existing terminal protocol. No Host command or cursor-setting
escape sequence is sent. `TerminalInputCursorStyleTests` covers style restoration,
split cursor-style sequences, wide characters, cursor position and visibility.

`TerminalInputProxyView` owns a native UITextView shadow document, not the
remote editor's full draft. Keyboards can insert paired quotes/brackets and
then move only their local selection back inside. Forwarding text differences
alone left the remote caret at the end; a toolbar Right could not move the
keyboard's hidden caret, so subsequent typing stayed inside the quotes.

- `TerminalInputCursorSynchronizer` tracks committed text **and** caret, converts
  UIKit UTF-16 offsets to whole-character steps, and preserves the unchanged
  prefix/suffix. A middle insertion does not delete/retype the closing quote.
- Native insert/delete/replace/marked-text operations defer delegate handling
  until the operation completes. Marked candidates remain local; unmark forwards
  one committed edit. Selection-only changes emit only Left/Right keys.
- Explicit tap navigation, toolbar input, paste and accessory keys start a new
  local keyboard context. A pending candidate is committed before external input;
  resetting the context sends no remote deletion. Native callbacks do not reset
  their own document. Copy/menu actions do not reset it either.
- Parent toolbar controls use the pane coordinator's existing FIFO alongside
  keyboard edits, instead of a separate toolbar queue. This preserves the order
  of quote insertion, caret movement and subsequent input, even before a flush.
- Voice no longer maintains an end-of-document shadow. It previews locally, then
  prepares external input and inserts the finalized text once. IME composition
  invalidates pending voice input before any candidate bytes are committed.

Coverage: `TerminalInputCursorSynchronizerTests` checks paired delimiters,
middle edits, Unicode offsets, reset boundaries and an old/new caret matrix.
`TerminalSelectionRoutingTests` covers native quote/candidate/navigation paths
and existing copy/menu behavior; `KeystrokeDebouncerTests` checks shared ordering.
Physical-device checks still need the user's third-party keyboard: type paired
quotes, Chinese text inside, then Right/tap outside and type more; repeat after
a wrapped-line tap, paste, voice input and switching panes.

## Cursor placement by single tap

### Mouse-reporting TUIs (September 29, 2026)

Codex 0.158.0 was observed enabling mouse reporting on the Host. Previously,
iOS disabled both automatic SwiftTerm mouse clicks and arrow-based cursor
placement in this mode: a single tap produced neither kind of input. The
same iOS client could therefore work against older Codex and fail after a
Host-side Codex upgrade. This is independent of the Host raw-input fast path.

Completed single taps now have exactly one owner:

- Existing selection consumes the tap; it cannot click through. Links still
  open locally, without also sending a terminal click.
- Ordinary terminal tabs toggle the keyboard when tapping
  the live terminal content, including output and blank cells. This does not
  depend on shell prompt punctuation and emits no input, even with a draft.
  Agent tabs retain the input-area behavior below. Alternate-screen and
  mouse-reporting programs retain their terminal interactions.
- An empty live input surface toggles the software
  keyboard through the existing parent/standalone keyboard intent. It emits no
  terminal keys or mouse packets. The known Codex `Ask Codex to do anything`
  placeholder counts as empty; grey color alone and the local keyboard's shadow
  text do not establish emptiness. Tapping a nonempty input area preserves cursor
  navigation or native TUI clicking and requests an open keyboard. Repeated taps
  never hide it; after hiding it, another input tap reopens it for continued typing.
  Bounded multiline drafts qualify; output, links and unrelated TUI menus do not.
  IME composition, inactive input, history and unstable redraws cannot toggle.
  The single-tap recognizer still waits for double/triple taps and long press,
  so the existing copy/paste menu and selection behavior are unchanged.
- Expanded **Codex Questions** uses its question header, focused answer prompt
  and footer to identify the answer separately from the popup. Header scanning
  follows the popup's unchanged two-column margins, allowing selected options
  to use a different background or inverse video. The answer itself still
  requires a consistent background and valid continuation indentation.
  Tapping the answer, its top/bottom padding or a multiline continuation opens
  the keyboard; repeated taps keep it open, including an empty answer. Choices,
  question text and footer hints are outside this region. Cursor visibility,
  stable redraw, active input, live-screen, IME, link and selection guards still
  apply. This only changes keyboard intent; existing terminal click/cursor
  routing remains in place and no answer is submitted automatically.
- Expanded asynchronous **Queued follow-up inputs** also recognizes the
  promptless `Type your answer` composer and inline custom-option answers.
  Recognition requires the shaded input, its indentation and the distinct
  `submit` / `skip` / `main prompt` (or `prev question`) footer, including wrapped
  hints and remapped keys. The focused answer paragraph and adjacent blank
  padding open the keyboard; question prose, preceding choices and footer hints
  do not. This adds to the existing Questions layout instead of changing its
  matching rules or terminal click routing.
- In mouse mode, an active, focused, mounted input view on the live screen
  sends a primary-button press/release. SwiftTerm encodes the negotiated mouse
  protocol; CtrlX collects its synchronous writes into **one raw-input batch**
  through the existing ordered input queue. X10 tracking sends press only.
  Coordinates are relative to the terminal's live screen, not the outer phone
  viewport or scrollback. Off-grid/history taps and marked-text composition
  cannot send clicks. The remote TUI owns hit testing, including multiline and
  wide-character cursor placement; CtrlX sends no speculative arrow fallback.
- With mouse reporting off, Agent tabs retain the arrow-based navigation below.

SwiftTerm's automatic mouse reporting remains disabled for gestures: only the
shared single-tap handler opts into the new path. Double/triple tap selection,
long press, URL handling and mouse-wheel pans retain their existing arbitration.
A native click starts a fresh keyboard shadow context without deleting remote
draft text. No global mouse preference, scrolling/inertia, layout, Host, Relay,
wire protocol or SwiftTerm fork change is needed. Rollout is **iOS only**.

`TerminalContentTapRoutingTests` covers all selection/link/input/mode/live-screen
combinations. `TerminalMouseClickTests` parses real mode sequences in SwiftTerm
and checks exact press/release bytes, protocol changes, alternate-screen redraw,
history offsets, grid bounds and pixel reporting. iOS-only
`TerminalSelectionRoutingTests` additionally checks the real view's raw batch,
IME/focus/history gates, unchanged multi-tap selection and the legacy arrow path.
`CodexQuestionInputAreaTests` covers expanded answer bounds, notes versus options,
multiline drafts, wrapped footer hints and incomplete/unknown layouts. SwiftTerm
ANSI regressions cover highlighted/inverse options (including wrapped labels),
notes padding and continuations, and broken surface boundaries; the native
selection-routing tests also cover these styles, Questions keyboard intent and input guards.
`CodexAsyncQuestionInputAreaTests` covers the captured Codex 0.165.0 layout,
promptless and custom answers, multiline input, footer variants and broken
boundaries. ANSI replay exercises the real blank input margins in dark and
light surfaces; iOS-native routing fixtures cover keyboard intent and the same
focus, selection, redraw, link and IME guards for both layouts.
An isolated real Codex 0.158.0/tmux probe verified insertion at clicked positions
in unsent single-line, explicit-multiline, Chinese and soft-wrapped drafts;
this verifies Codex's mouse handling, not end-to-end iPhone gesture delivery.

### Mouse-off cursor navigation

- The original same-row shortcut is retained. Cross-row taps additionally need
  a recognizable live input surface: a prompt (`›`, `❯`, or `>`) with a shaded
  background, or an unshaded prompt enclosed by two horizontal borders. The
  cursor must be inside that same surface, and continuation rows must retain
  the input gutter. Background color or screen position alone is insufficient.
- Explicit newlines and visually wrapped rows use the editor's Up/Down keys.
  Ctrlx waits for the returned cursor before calculating Left/Right steps;
  it never guesses a remembered column or uses Home (which can jump to the
  start of a *logical* line instead of the tapped visual row). This matches
  [Codex's textarea navigation](https://github.com/openai/codex/blob/main/codex-rs/tui/src/bottom_pane/textarea.rs).
- Wide glyphs are one step, including their unstyled continuation cells.
  Prompt gutters and space beyond a short line clamp to the editable text;
  trailing blank padding is not clickable. Internal blank lines are supported.
  An ambiguous blank trailing draft line cannot be distinguished from padding
  unless it contains the live cursor. Unrecognized editors retain same-row
  placement only, rather than guessing a range that could navigate history.
- There is at most one outstanding batch of navigation keys, including same-row
  Left/Right. While waiting for its actual cursor feedback, keep only the latest
  valid tap in the same captured input region. Once that batch finishes, plan
  from the returned cursor directly to the latest target (skip obsolete column
  corrections). Never compute repeat-tap deltas from an unconfirmed cursor.
- A tap during hidden/synchronized redraw can be deferred when its nonblank row
  identifies a bounded input surface. No keys are sent until the real cursor is
  visible, synchronization ends, and it is inside that unchanged surface. Body,
  ambiguous blank padding and unrecognized shell rows do not opt into deferral.
- Each outstanding batch or initial redraw deferral expires after two seconds
  without retries; more taps do not extend an outstanding batch's deadline.
  Input-cell or viewport changes invalidate the request. Typing, IME composition
  (even if abandoned), parent-owned voice/shortcut input, selection, dragging,
  loss of focus, stream replacement and resize cancel both the batch's remaining
  correction and the queued destination. No buffer reset, forced scroll, polling,
  redraw timer, or terminal-stream change is involved.
- Single taps still wait for double/triple-tap recognition to fail. Removing this
  arbitration would move the remote cursor before a copy-menu tap is recognized;
  the copy/selection gesture contract is intentionally unchanged.

Coverage: `TerminalMultilineCursorNavigationTests` exercises region boundaries,
short/empty/wide-character lines, actual-column correction and stale feedback.
`TerminalCursorNavigationTests` covers latest-valid-tap coalescing, both-axis
feedback, redraw deferral, bounded timeout and cancellation of queued targets.
`TerminalCursorSnapshotTests` parses real SGR/DECTCEM bytes in SwiftTerm (with
and without scrollback). iOS `TerminalSelectionRoutingTests` additionally covers
feedback split across feeds, cancellation and unchanged selection/IME routing.

## Current input-row selection contract

- SwiftTerm's iOS `shouldBeginSelection(at:)` hook runs immediately before a
  double/triple tap creates a local selection. The default allows selection.
  A veto consumes the recognized tap; it does not fail the recognizer and fall
  through to single-tap cursor movement or URL opening.
- Ctrlx retains its original same-row heuristic for this hook, independently
  of the expanded single-tap navigation region:
  input must be enabled and focused, mouse reporting must be off, the inner
  terminal must be showing the live screen, and the hit must be on the current
  cursor row. A matching tap opens the standard menu at the hit without
  creating a selection, enabling handle dragging or sending keys. The hook
  controls automatic selection, **not** whether the menu can be opened.
- Without a terminal selection, the menu offers Paste / Select / Select All;
  Copy becomes available after an explicit selection. Select uses the tapped
  buffer position, including when the viewport has a nonzero scroll offset.
  An existing selection is preserved; no input text or placeholder is copied
  implicitly. Select All retains SwiftTerm's terminal-wide scope.
- The transparent `TerminalInputProxyView` remains the keyboard/IME first
  responder, but resolves Copy / Paste / Select / Select All to the visible
  terminal via `target(forAction:withSender:)`. Its shadow document is context
  for typing, not the source for terminal selection or clipboard commands.
- This is **not** semantic detection of a whole TUI editor. Adjacent rows of a
  multiline draft, history, inactive panes and mouse-mode TUIs retain selection.
  Do not broaden this copy-menu rule using the single-tap navigation region.
- Handle dragging, its magnifier/scroll exclusivity, single-tap selection exit,
  explicit copy actions and the separate copy page are unchanged. The hook does
  not modify terminal bytes, sizing or viewport synchronization.
- While terminal text is selected, incoming bytes are retained locally in order
  instead of redrawing or removing the selected rows. Copy, deselection and new
  input resume that output. A resize drains it before reflow; an authoritative
  reset discards obsolete pending bytes. The queue is limited to 1 MiB; reaching
  that limit ends selection and resumes output without dropping bytes.

Regression coverage: Ctrlx's `TerminalCursorTapNavigationTests` and iOS-only
`TerminalSelectionRoutingTests` exercise real double/triple tap handlers,
menu position, responder-chain action routing, native typing and marked-text
commits. The fork's iOS-only `IOSSelectionTapTests` covers menu-only taps,
explicit selection, scrolled
coordinates, existing selection preservation, single-tap exit and
mouse-reporting bypass. Unhosted package tests dispatch actions to the resolved
responder directly. `TerminalMenuHostTests`, run in a UIKit application host
with `CTRLX_MENU_UI_TESTS=1`, additionally checks actual menu presentation,
first-responder dispatch, clipboard contents and exact-once paste. It is
explicitly skipped in ordinary unhosted package runs, whose runner has no
foreground app responder chain for system menus and pasteboard reads.

## SwiftTerm Source Files

| File | Purpose |
|------|---------|
| `iOSTerminalView.swift` | iOS-specific TerminalView implementation |
| `AppleTerminalView.swift` | Shared rendering code (iOS + macOS) |

## Vertical Scrolling (Scrollback)

SwiftTerm fully supports vertical scrolling for terminal scrollback history.

### How It Works

1. **Content Size**: Set based on total buffer lines
   ```swift
   contentSize = CGSize(
       width: CGFloat(displayBuffer.cols) * cellDimension.width,
       height: CGFloat(displayBuffer.lines.count) * cellDimension.height
   )
   ```

2. **Scroll Position**: `contentOffset.y` determines which buffer lines are visible
   ```swift
   // In visibleRows calculation
   let topVisibleLine = contentOffset.y / cellDimension.height
   let bottomVisibleLine = topVisibleLine + frame.height / cellDimension.height - 1
   ```

3. **Rendering**: `drawTerminalContents()` uses `contentOffset.y` to determine which rows to render

### Scroll Methods

| Method | Description |
|--------|-------------|
| `scroll(toPosition: Double)` | Normalized position (0.0 = top, 1.0 = cursor position) |
| `scrollUp(lines: Int)` | Scroll up by N lines |
| `scrollDown(lines: Int)` | Scroll down by N lines |
| `scrollTo(row: Int)` | Jump to specific row |
| `pageUp()` / `pageDown()` | Scroll by one page |

### Important Note

`scroll(toPosition: 1)` scrolls to the **cursor position**, not necessarily the absolute bottom of content. The cursor is typically at the bottom, but this distinction matters.

## Horizontal Scrolling (NOT Supported)

**Critical Finding**: SwiftTerm does NOT support horizontal scrolling for wide terminals.

### Evidence

1. **contentOffset.x is hardcoded to 0** in `updateScroller()`:
   ```swift
   // iOSTerminalView.swift:992
   contentOffset = CGPoint(x: 0, y: CGFloat(displayBuffer.lines.count - displayBuffer.rows) * cellDimension.height)
   ```

2. **Rendering ignores contentOffset.x** - `lineOrigin.x` is always 0:
   ```swift
   // AppleTerminalView.swift:1209
   let lineOrigin = CGPoint(x: 0, y: frame.height - offset)
   ```

3. **No horizontal scroll gesture handling** - While `showsHorizontalScrollIndicator = true` is set, the terminal content won't pan horizontally.

### Impact

For wide terminals (more columns than fit on screen), the content is clipped on the right. There's no way to scroll horizontally to see clipped content using SwiftTerm alone.

## Ctrlx's Solution: Outer Scroll View + Content-Sized Terminal

Ctrlx wraps TerminalView in an outer UIScrollView. The terminal view is sized to match the terminal content exactly, and the outer scroll view handles both horizontal (wide terminals) and vertical (tall terminals) scrolling.

### Architecture

```
┌─────────────────────────────────────────────────────────────┐
│ Outer UIScrollView (horizontal + vertical scrolling)        │
│ ┌─────────────────────────────────────────────────────────┐ │
│ │ InteractiveTerminalView (SwiftTerm subclass)            │ │
│ │ - Width: exact terminal width (cols × cellWidth)        │ │
│ │ - Height: exact terminal height (rows × cellHeight)     │ │
│ │ - Min height = screen height (short terminals fill it)  │ │
│ │ - SwiftTerm handles scrollback via internal scrolling   │ │
│ └─────────────────────────────────────────────────────────┘ │
└─────────────────────────────────────────────────────────────┘
```

### Why This Works

1. **TerminalView width = exact terminal width**: SwiftTerm renders all columns
2. **TerminalView height = exact terminal height**: SwiftTerm's `processSizeChange` sees a frame that matches the host terminal dimensions, so it never resizes the buffer
3. **Minimum height = screen height**: Short terminals fill the screen (no gap at bottom)
4. **Outer scroll view**: Handles horizontal scrolling for wide terminals AND vertical scrolling when the terminal is taller than the screen (e.g., a 65-row host on a ~53-row iPhone)
5. **SwiftTerm internal scroll**: Handles scrollback history navigation

### The Problem: SwiftTerm Auto-Resize Destroys Content

SwiftTerm's `layoutSubviews` calls `processSizeChange(newSize: bounds.size)`, which computes `newRows = height / cellHeight` and resizes the terminal buffer to match. When the host terminal has more rows than fit on the iOS screen (e.g., a 65-row macOS terminal on a ~53-row iPhone), SwiftTerm shrinks the buffer, destroying bottom rows including DECSTBM scroll region footers (see GitHub issue #244).

### The Fix: Content-Sized Terminal View

Instead of constraining the terminal view to the screen height and fighting SwiftTerm's auto-resize, the terminal view is constrained to match the terminal content height exactly:

```swift
// Height: at least screen height, prefers exact terminal height
terminalView.heightAnchor.constraint(
    greaterThanOrEqualTo: scrollView.frameLayoutGuide.heightAnchor
)
let heightConstraint = terminalView.heightAnchor.constraint(
    equalToConstant: exactHeight
)
heightConstraint.priority = .defaultHigh
```

This ensures:
- **Short terminals** (rows fit on screen): `greaterThanOrEqualTo` fills the screen, SwiftTerm resizes to match — identical behavior to before
- **Tall terminals** (rows exceed screen): `equalToConstant` at `.defaultHigh` expands the view to fit all rows, SwiftTerm's `processSizeChange` sees the correct frame and preserves all rows including footers
- **No buffer corruption**: SwiftTerm never resizes the buffer to a smaller size, so no rows are destroyed
- **Natural scrolling**: The outer scroll view provides vertical scrolling to reach footer content, same as horizontal scrolling for wide terminals

### Previous Approach: Managed Terminal Size (Abandoned)

An earlier attempt used a `managedTerminalSize` property to restore terminal dimensions after SwiftTerm's `layoutSubviews` shrunk the buffer. This approach had fundamental issues:

1. **Buffer corruption**: The resize dance (65→53→65) during layout pushed rows to scrollback then pulled them back, corrupting buffer state
2. **Scroll position conflicts**: SwiftTerm's `updateScroller` and `scrolled(source:yDisp:)` callbacks reset `contentOffset` based on `displayBuffer.rows`, conflicting with our positioning
3. **cellHeight mismatches**: FontMetrics calculations differed slightly from SwiftTerm's internal `cellDimension`, making cursor-aware scroll positioning unreliable
4. **Complex workarounds**: Required overriding `sizeChanged`, `contentOffset`, `blockScrollChanges` flags, and async dispatch chains — all fragile and interdependent

The content-sized approach avoids all these issues by working WITH SwiftTerm's layout instead of against it.

## InteractiveTerminalView Subclass

Ctrlx extends SwiftTerm's `TerminalView` with `InteractiveTerminalView`:

### Features

1. **Keyboard Input Control**
   ```swift
   var inputEnabled = false
   override var canBecomeFirstResponder: Bool { inputEnabled }
   ```

2. **Scroll Preservation During Updates**
   ```swift
   var preserveUserScroll = false
   private var blockScrollChanges = false

   override var contentOffset: CGPoint {
       get { super.contentOffset }
       set {
           if blockScrollChanges { return }
           super.contentOffset = newValue
       }
   }
   ```

3. **Feed with Scroll Preservation**
   ```swift
   func feedPreservingScroll(_ bytes: ArraySlice<UInt8>) {
       if preserveUserScroll {
           let maxScrollY = max(0, contentSize.height - bounds.height)
           let isAtBottom = maxScrollY <= 0 || super.contentOffset.y >= maxScrollY - 5
           blockScrollChanges = !isAtBottom
       }
       feed(byteArray: bytes)
       blockScrollChanges = false
       setNeedsLayout()
   }
   ```

   This prevents new content from auto-scrolling when the user has scrolled up to read history.

## TerminalState Bridge

`TerminalState` is an `@Observable` class that bridges SwiftUI and UIKit:

| Property/Callback | Purpose |
|-------------------|---------|
| `onData` | Feed data to terminal |
| `onResize` | Handle dimension changes |
| `scrollToBottom` | Scroll terminal to bottom (callable from SwiftUI) |
| `makeTextSnapshot` | Capture retained local terminal text for the copy surface |
| `onInitialContentLoaded` | Called once after initial content is fed |

### Scroll-to-Bottom Implementation

Both the inner terminal (scrollback) and outer scroll view (tall terminal overflow) are scrolled:

```swift
terminalState.scrollToBottom = { [weak terminalView, weak scrollView] in
    guard let terminalView else { return }
    // Inner: scroll SwiftTerm's scrollback to bottom
    terminalView.scrollToBottom()
    // Outer: scroll to show the bottom of a tall terminal
    if let scrollView {
        let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        scrollView.contentOffset.y = maxY
    }
}
```

Called on:
- Initial content load (after 100ms delay for layout)
- Keyboard show (after 350ms delay for animation)

## Key Constraints and Limitations

### Text Selection Across the Outer Viewport

The Host bootstrap restores the native normal/alternate buffer state together
with captured text and cursor, including when the Viewer joins an already-running
TUI, reconnects or resynchronizes. The saved normal screen is rebuilt before
entering an alternate screen, so leaving the TUI restores its original content
and cursor. Without that mode restoration, the Viewer mistakes fullscreen Codex
for normal history and sends selected drags to the outer viewport. This correction
is in the Host snapshot producer; existing iOS selection routing consumes the
restored mode without Agent-name heuristics.
The Host bounds snapshot coordinates and handles the unset saved cursor used
by modes 47/1047. On alternate-screen exit it resynchronizes from tmux, because
a saved-screen capture taken after narrowing can omit cells that tmux restores
on exit. This uses the existing ordered stream reset for Mac and iOS Viewers.

The pinned SwiftTerm fork distinguishes selection-handle drags from ordinary pans and
auto-scrolls near the vertically clipped viewport edges. CtrlX installs itself as the
delegate of lazily added pans that have no delegate, so SwiftTerm's handle hit test is
actually consulted. A drag away from the handles scrolls while retaining the selection;
a handle drag extends it with the existing magnifier and edge scrolling.

During normal-buffer selection, CtrlX enables the inner history pan and releases the outer
viewport's mouse-mode vertical lock. That lock is decided at drag start and retained
through deceleration, so output clearing the selection cannot move the viewport back to
the drag's starting Y. Repeated mouse-mode reports disable only the native mouse pan
installed by SwiftTerm, preserving the existing selection handles.

In a normal buffer, selection and retained history keep wheel input local. Copying or
clearing a selection in history leaves local scrolling enabled until the inner terminal
returns to its live tail. This uses the visible content offset and native bottom geometry, rather
than `yDisp` alone: accessibility paging can change the former without updating the latter.
The resting tail is the live screen's first-row offset capped by UIKit's maximum offset;
bottom insets must not require scrolling past the position reached by SwiftTerm itself.
Forward accessibility paging uses native terminal scrolling for its last page, so an inset
combined with a partial-row viewport reaches the same tail; earlier pages keep native paging.
Offset and layout changes also refresh local scroll availability. A subsequent gesture
at the live tail can then send remote wheel input again. Horizontal
overflow remains owned by the outer viewport; selection does not enable Window switching.
Both normal and alternate-screen selections keep scrolling local. A drag away from
the handles moves the retained content through the inner history or outer viewport;
it cannot send a remote wheel that replaces the cells under the highlight. A handle
drag extends the selection, including across clipped viewport edges. Terminal output
is held until selection ends, so both the highlighted text and Copy refer to the same
content. This does not fetch history owned only by a fullscreen TUI: leave selection
before asking that application to scroll further back. After selection ends, normal
remote wheel routing and Codex's three-row compensation resume. Horizontal overflow
and selection handles retain their own gestures; Window switching remains disabled
while selecting.

Selection drags also reserve the terminal viewport against native edge Back and iOS 26
content Back. A viewport-local pan guard allows the selection handles and both scroll
views to keep recognizing; it never changes the navigation controller's gestures or
delegates. The guard captures selection at touch-down, so clearing it during output
cannot turn that drag into navigation. The next unselected touch resumes normal Back
and Window swiping. Back protection also works when there is no adjacent Window.
Switching from local scrolling back to remote wheel input calls native tail scrolling once
to clear both SwiftTerm history-freeze flags. Touch and momentum returns then follow newly
appended output; remaining in history never forces a jump to the live screen.

Resizing is not an appropriate copy workaround:

- Sending `ResizeTmuxPane` ultimately runs `tmux resize-window`, changing the shared tmux
  window for the Mac and every viewer.
- Resizing only the local SwiftTerm buffer makes it disagree with control sequences emitted
  for the host dimensions and reintroduces the buffer corruption described above.
- Multiple viewers would compete for the shared window size and require fragile restoration
  when a viewer disconnects.

The separate copy view keeps the terminal dimensions unchanged and creates a static text
snapshot from the local SwiftTerm buffer only when requested. A native read-only
text view owns selection in that snapshot, so iOS provides normal cross-screen selection,
copy, and Select All without a relay request. The live terminal remains the source of truth;
closing and reopening the copy view refreshes the snapshot.

The snapshot walks SwiftTerm's active scroll-invariant lines, including retained scrollback,
and removes only terminal cell padding on the right. It explicitly skips the null cells that
follow wide characters; SwiftTerm's generic buffer export does not do that and would put an
invisible NUL after Chinese or other double-width glyphs. Alternate-screen applications are
read from the active alternate buffer rather than stale normal-buffer history.

The Window toolbar orders its controls as Copy, Images, Fit, then Agent commands
(the last control is omitted for non-Agent windows). Each streaming pane supplies
its existing copy action, and the Window invokes only the selected pane's action;
panes no longer add their own toolbar Copy item in this layout. Standalone terminals
retain their original Copy control. This avoids duplicated toolbar items and makes
the copied buffer unambiguous. The sheet receives an
immutable value: new terminal output continues normally but cannot move or invalidate the
user's current selection.

The snapshot copy page remains useful when live output would change the selected text.
Neither direct selection scrolling nor the snapshot changes tmux sizing.

### SwiftTerm Limitations

| Limitation | Impact | Workaround |
|------------|--------|------------|
| No horizontal scrolling | Wide terminals clipped | Outer scroll view wrapper |
| contentOffset.x always 0 | Can't pan horizontally in terminal | Outer scroll view |
| Frame = terminal size expected | Can't make terminal smaller than buffer | Accept full-size frame |
| updateScroller() not overridable | Can't customize scroll behavior | Content-sized view avoids the need |

### Ctrlx Constraints

| Constraint | Reason |
|------------|--------|
| Terminal dimensions from Mac | Must display exact same content |
| Need horizontal scroll | Mac terminals often wider than phone |
| Need scroll preservation | Don't lose place when content updates |
| Single-scroll UX | Users expect one scroll gesture |

## Future Improvements

### Option: Contribute to SwiftTerm

To enable native horizontal scrolling:

1. Modify `updateScroller()` to preserve `contentOffset.x`
2. Modify `drawTerminalContents()` to offset rendering by `contentOffset.x`
3. Add configuration for horizontal scroll behavior

This would allow eliminating the outer scroll view entirely.

### Current Status

The content-sized terminal view approach works correctly for both short and tall terminals. SwiftTerm handles its own buffer sizing naturally, and the outer scroll view provides horizontal and vertical scrolling as needed. The complexity is minimal — just Auto Layout constraints in `TerminalStreamContainerView`.

## References

### SwiftTerm Source (from .build/checkouts/)

- `SwiftTerm/Sources/SwiftTerm/iOS/iOSTerminalView.swift`
- `SwiftTerm/Sources/SwiftTerm/Apple/AppleTerminalView.swift`

### Ctrlx Source

- `CtrlxPackage/Sources/CtrlxFeature/Views/LiveTerminalView.swift` - Main terminal view
- `CtrlxPackage/Sources/CtrlxFeature/Views/InteractiveTerminalView.swift` - SwiftTerm subclass
