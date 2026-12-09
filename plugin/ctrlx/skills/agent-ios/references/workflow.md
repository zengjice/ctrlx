# Agent iOS workflow

Use `ctrlx ios` in the calling Codex, Traex, native Claude Code or Antigravity's local CtrlX tmux workbench.
Currently supports iOS Simulator only.
Authority follows the socket caller's nearest supported agent process, never an
environment token or focused tab.

- Codex: start a new session with `ctrlx ios run -- codex`; it adds the required
  `--no-daemon` (verified with 0.162.1). Remote endpoints are rejected.
- Traex: start with `ctrlx ios run -- traex` (or `traecli`); the same local
  `--no-daemon` policy is verified with Traex 0.213.1.
- Antigravity: start native `agy` directly in the CtrlX terminal. Its tool processes
  retain the native process ancestry; do not add Codex's `--no-daemon` flag.
- Claude Code: start native `claude` directly in the CtrlX terminal. The native
  `claude/versions/<version>` installation path is recognized. `ctrlx ios run` is
  for Codex-family CLIs; do not pass `claude` or add Codex's `--no-daemon` flag to Claude.

These launch commands start a new agent, not a repair for an existing session's
identity. If identification or pane routing fails, report the error and the
appropriate terminal launch command; do not launch a nested agent or borrow
another pane's identity. Older Node-based Claude Code is not supported.

Read [capabilities and limits](operations.md#capability-coverage) when assessing
unsupported tasks, native limitations or validation scope.

Start with `ctrlx ios identity` and `ctrlx ios devices`. `open` reuses this
pane's default device only if your agent owns it; a human-created or another
agent's default is rejected. Use `open --new` to create your own separate device,
subject to capacity; `claim` cannot adopt someone else's device. Use `inventory` for
installed runtime/type IDs. Use the returned CtrlX device ID below:

```sh
ctrlx ios open
ctrlx ios status --device <id>
ctrlx ios install --device <id> --app /absolute/path/App.app
ctrlx ios launch --device <id> --bundle com.example.app
ctrlx ios snapshot --device <id>
ctrlx ios tap --device <id> --x 196 --y 210
ctrlx ios paste --device <id> --text '测试文字 🙂'
ctrlx ios screenshot --device <id> --output /tmp/new-simulator.png
ctrlx ios close --device <id>
```

Human **New iOS Simulator** creates an independent session tab. A person may
explicitly authorize one live Agent to use it. `devices` then includes it with
`ownership: authorized`; continue using its exact device ID. It remains human
owned: do not close, erase, or delete it. Human input pauses your writer; only a
person's **Return Control to Agent** resumes it. `claim` cannot reclaim an
authorized human device. Revocation or Agent exit removes access and stops its
Agent recording without closing the device. After resuming the same native
conversation in the same pane, run `identity` and `devices` again: an updated Host
can verify the new process and reconnect its resources. Plugin/CLI versions are
not identity. Human pause, revocation and the original session scope still apply;
forks, other conversations/panes and subagents do not inherit authorization.
Grants never survive a Host restart.

`open` returns the live agent's CtrlX device ID and its UDID.
CtrlX has a private device set and defaults to two open devices; change the limit
with `config --max-devices 8`. `resources` reports pressure, reclaimable memory,
swap and free disk. Boot requires normal pressure and the configured reserves.
`close` or ten idle minutes without local display/viewer activity shuts down
Agent-owned devices, keeping data. When the owning process exits, devices with a
verified native conversation remain available for human use and same-conversation
resume until that idle limit. Devices without verified identity still close on exit. Independent human devices remain
until explicitly closed or the Host shuts down. Opening a closed guest assigns a new ID.
Closing the Host workbench only detaches its view. Paired Mac/iOS Viewers can
observe it, or explicitly Take Control for touch and clipboard operations when
the Host advertises workspace clipboard support. Viewer control prevents agent
writes; do not reclaim after a human takeover. Updated iOS Viewers can explicitly
Close Tab when the Host advertises simulator closing support; this shuts down
the shared device after recording cleanup. Leaving the tab only releases control.
Read operations for cleanup, `pinch` and `record-start` / `record-stop`.

`show --device <id>` selects an owned tab; add `--split` to place it in the right
pane. Repeating `--split` preserves that placement. `open` and `show` only select
tabs when the Host workbench has keyboard focus and the user is viewing the same
local session. Otherwise the device remains available in the background; these
commands do not switch sessions or bring a window forward.

`open --profile balanced` applies a fixed service profile before connecting the
worker. The default is `standard`. Declare required features with `--requires
push,storekit,widgets,siri`; CtrlX keeps their dependencies and verifies service
configuration. Test required app features in the selected profile. `metrics --device
<id>` reports this simulator's process-tree footprint and CPU plus system resources.

Read a fresh snapshot or screenshot before coordinate input. Gestures check
device geometry and reject rotation during input. Coordinates and AX frames use
logical points from the screen's top-left, excluding the letterbox. Re-read after
navigation, rotation or app changes. Node indices apply to one observation.
A partial tree cannot prove absence, uniqueness or secure-field privacy.

For visual inspection, open the saved PNG with your image viewer.
Writing PNG or reading AX does not prove you saw it. Report unavailable image viewing.

`key` uses USB HID: Return 40, Backspace 42, Tab 43, Space 44, arrows 79–82.
`paste` writes the simulator clipboard and sends Command+V. Verify the field:
controls or keyboard settings can block paste. This does not test per-character
typing or IME composition. Snapshots omit secure values.
For `paste --via-menu`, caret movement and iOS 27 secure emoji editing, read operations.

Human touch or keyboard input takes control immediately and cancels agent input.
If asked to continue, `ctrlx ios claim --device <id>` explicitly returns
the writer to the agent. Do not automatically claim after a human takeover.

Screenshots require a new path; install requires a simulator `.app`.
`terminate --bundle` stops an app. `open-url --url` returns acceptance only:
iOS may ask to open the target app. Inspect the prompt, confirm the intended app,
then verify delivery; do not resend while confirmation is pending. After opening,
wait for the app's content; AX may be partial during the transition.
`launch --bundle` waits for native Scene activation, up to 30 seconds by default
(`--timeout-ms 1...60000`). Timeout can follow a successful launch: observe before
acting. Timed-out writes are never retried automatically.

Current native transport requires CoreSimulator 1155.4 or newer. Local simulator
display/input do not use screen recording, desktop mouse automation or a Relay.
Read [operations](operations.md) for targets, storage, gestures, recording and environment.
`batch --input actions.json` runs up to 16 actions; see operations.
