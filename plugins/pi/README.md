# pi plugin for CtrlX

A bundled CtrlX integration for
[pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent)
sessions in tmux. The Python sidecar owns installation, state, projects and
OTLP telemetry; the native `PiPluginCore` adapter adds verified text workflows,
tracked Agent messages, model/thinking controls, Fork, Exit and Resume, and
workspace recovery. These capabilities are available to Mac and iOS Viewers
through their Host.

Automation and model controls require **pi 1.7.x** and bridge **0.2.0**. Older
pi 0.80.3 retains lifecycle/telemetry monitoring, without workflow admission.
Pi itself and Python 3 must already be installed; CtrlX does not install the
Pi CLI or change its provider credentials.

## Architecture

pi has a first-class **extension system** (TypeScript modules loaded via jiti
from `~/.pi/agent/extensions/`) with a rich lifecycle event bus, so this plugin
observes pi through an extension. Three pieces:

```
 pi (Node)                           CtrlX (Mac app)
 ┌──────────────────┐                ┌────────────────────────────────┐
 │ ctrlx.ts      │  ingress sock  │ IngressSocketServer            │
 │ (event bridge) ──┼───4-byte-LP───▶│   → SidecarPluginCore          │
 │   subscribes to  │  JSON frame    │     → translate_event RPC      │
 │   session_start/ │                │        ┌─────────────────────┐ │
 │   agent_start/…  │                │        │ bin/sidecar (Python)│ │
 └────────┬─────────┘                │        │  frame→PluginEvent  │ │
          │ OTLP /v1/logs            │        └─────────────────────┘ │
          └──── (telemetry) ────────▶│ OTLPReceiver                   │
                                     └────────────────────────────────┘
```

1. **`pi-bridge/ctrlx.ts`** — a pi extension (auto-loaded from
   `~/.pi/agent/extensions/`, TypeScript, no compile step). It subscribes to
   pi's event bus and forwards compact frames to CtrlX's Unix-domain
   *ingress socket*. It bakes in the socket path, plugin id, and OTLP endpoint
   at install time and passes through `TMUX_PANE` (routing) and the project dir.
2. **`bin/sidecar`** — the long-lived Python process CtrlX spawns. It maps
   the bridge's frames to CtrlX's `AgentState` and native workflow events.
3. **`CtrlxPackage/Sources/PiPluginCore/`** — optional native capabilities around
   `SidecarPluginCore`; the shared runtime still uses the plugin protocols.
   Canonical assets in this folder are mirrored into
   `CtrlxServerFeature/PluginBundles/plugins/pi/`. The resource parity test
   prevents the shipped bridge from drifting from this source.

Unlike opencode, **no synthetic lifecycle frames are needed**: pi fires real
events at both ends of a session's life (`session_start` on launch and on
`/new` / `/resume` / `/fork`; `session_shutdown` on quit — including Ctrl+C,
Ctrl+D, SIGHUP, and SIGTERM), and brackets every prompt with
`agent_start`/`agent_settled` on pi 1.7. `agent_end` may precede queued work or
retries and is not a completion boundary on that version. The sidecar needs no working/seen
state machine — the mapping is a pure function of the incoming frame.

## Event mapping

| pi event | → CtrlX state |
|---|---|
| `session_start` (launch, `/new`, `/resume`, `/fork`, `/reload`) | `idle` (session appears / attention cleared) |
| `agent_start` (user prompt submitted) | `working` |
| assistant `message_start`, after the user entry is durable | exact native submission receipt + `working` |
| `agent_settled`, successful final assistant | `doneWorking(summary)` + native Stop candidate |
| `agent_settled`, error or aborted (Esc) | `doneWorking(errorMessage)` + native failure |
| `session_shutdown`, `reason: quit` | `sessionEnded` (session removed) |
| `session_shutdown`, other reasons | ignored — a `session_start` follows immediately |

The bridge's wire event remains named `agent_end`. Its notification summary is
trimmed to 300 characters; workflow evidence keeps the full answer and native
user-entry ID. The Host's ordinary workflow notification policy applies.

## Native automation

- **Text workflows and Agent messages:** receipts use the persisted user entry
  ID, exact input and absolute transcript path. Submission is emitted at the
  first assistant start, because pi's user `message_end` precedes persistence.
  At `agent_settled`, the extension appends `ctrlx.turn_end` to the native JSONL
  session tree. Completion requires the correct session/branch, matching native
  assistant text and successful stop reason, and the Host's Stop evidence.
  Individual assistant messages cannot prematurely hand off queued work.
- **Models:** discovery uses pi's structured `get_available_models` RPC in an
  isolated, sessionless process with extensions disabled. Provider identity and
  supported thinking levels are retained. Selection uses the native `/model`
  command and verifies the actual TUI footer; a draft is never overwritten.
- **Fork/recovery:** `ctrlx.launch` captures safe startup options in the session.
  Native `--fork` / `--session` preserve the source executable, provider/model,
  resource paths and configuration/session directories. Unknown or sensitive
  startup flags and package/URL resource specifiers block inheritance instead of
  being silently discarded or converted into local paths. Sessions
  predating the new bridge need `/reload` before their options can be inherited.
  Use `PI_CODING_AGENT_DIR` / `PI_CODING_AGENT_SESSION_DIR` for custom roots so
  the Host can locate them after pi rewrites its process title.
  Ordinary Fork uses the verified source roots to find history while retaining
  the target launch defaults; source-configuration Fork also inherits the source
  executable and environment. An unresolvable CLI is rejected before Exit and
  Resume can terminate the source; Node/Bun cannot stand in for the pi launcher.
- **Skills:** Install also links the bundled CtrlX skills into pi's `skills/ctrlx`
  directory. An unrelated existing path is preserved and reported as a conflict.

## Session lifecycle (start / exit)

- **Start** — pi emits `session_start` natively when a session starts, loads,
  or is replaced. The sidecar maps it to `idle`, so the session shows up in the
  sidebar (idle moon glyph + project name) before the first turn.
- **Session replacement** — `/new`, `/resume`, `/fork`, and `/reload` tear down
  the old session runtime (`session_shutdown` with that reason) and immediately
  start the next one (`session_start`). The sidecar ignores non-quit shutdowns —
  ending the CtrlX session there would flicker the sidebar row — and the
  follow-up `session_start` re-stamps the same pane with the new pi session id.
- **Exit** — pi emits `session_shutdown` with `reason: "quit"` on Ctrl+C,
  Ctrl+D, SIGHUP, and SIGTERM. The bridge **awaits** the frame flush in its
  handler so the frame lands before the process dies, and the sidecar emits
  `AppAction.sessionEnded` keyed by the **pane id** (the host ends sessions by
  pane). `closePaneEligible` honors the `close_pane_on_session_end` setting
  (default off → the pane stays open). The one uncovered case is a **hard kill**
  (`SIGKILL`/crash): pi can't run handlers, so the stale session lingers until
  CtrlX next reconciles.

pi runs tools without interactive permission gating (extensions can add gates,
but core pi has none), so this plugin never emits the `awaitingPermission` /
`awaitingReplies` form states.

## Telemetry (token / cost / latency meter)

pi sessions get the same per-session meter as Claude Code (issue #617). pi's
`message_end` event fires once per finalized message, and an assistant message
carries a complete `usage` block (tokens, cache, cost) plus provider/model — so
the bridge POSTs one OTLP/JSON log record per assistant message to CtrlX's
loopback OTLP receiver (`/v1/logs`, plain `fetch`, fire-and-forget). Telemetry
never rides the ingress socket.

- The record's event name is `pi.api_request` and its attributes mirror
  Claude's `api_request` vocabulary exactly (`input_tokens`, `output_tokens` —
  pi already folds thinking output into `usage.output`, `cache_read_tokens`,
  `cache_creation_tokens`, `cost_usd` — pi computes cost itself, `duration_ms`
  = wall-clock `message_start`→`message_end`, `model`), so the manifest's
  `otlp` declaration (`{"namespace": "pi"}`) is all the host needs to
  aggregate it additively.
- **Join key:** `session.id` carries pi's session UUID
  (`ctx.sessionManager.getSessionId()`) — the same id the sidecar reports in
  every `PluginEvent`, which is what the host uses to stamp the pane's
  telemetry join key. The meter follows the pane's *active* pi session;
  `/new` / `/resume` reset the visible meter like Claude's `/clear` (the
  receiver keeps each session's running totals, so switching back restores
  them on the next completed message).
- **Endpoint baking:** the pi process doesn't inherit CtrlX's env, so the
  sidecar substitutes `__CTRLX_OTLP_ENDPOINT__` in the bridge at `install`
  time (from the `initialize` env's `otlpReceiverEndpoint` — the port the
  receiver *actually* bound that launch), exactly like the ingress socket path.
  Running the bridge straight from the repo falls back to the
  `CTRLX_OTLP_ENDPOINT` env var for smoke tests. If no receiver was running
  at install, an empty endpoint is baked and telemetry stays off. Re-run
  **Install** after the fact (or after the receiver's port changes) to re-bake.

## Install

```bash
# In CtrlX Settings → Agents → pi, click Install.
# Then restart pi or use /reload in its terminal.
# Default extension: ~/.pi/agent/extensions/ctrlx.ts
# Default skills link: ~/.pi/agent/skills/ctrlx
```

`ctrlx plugin list` shows `pi` (source `bundled`). A folder-dropped plugin cannot
shadow the bundled Pi adapter. `scripts/dev-install.sh` remains useful with
older Hosts that do not bundle pi. Start pi in a
CtrlX-managed pane (`pi`) and drive a turn — the session appears in the
sidebar, flips to working while the model streams, and to "needs attention"
when the turn finishes.

## Projects in the "+" menu

pi projects appear in CtrlX's sidebar "+" (new session) menu, the same as
Claude Code / Codex. pi keeps per-project session directories under
`~/.pi/agent/sessions/`; the directory name is a lossy munging of the cwd, but
every session file's **first line** is a `SessionHeader` carrying the exact
`cwd` — so the sidecar reads the newest `.jsonl`'s header per directory on
`refresh_projects` (fired at startup and every ~60s) and on `initialize`, and
emits `set_projects`. Projects whose directory no longer exists are filtered
out; `lastUsed` (the newest session file's mtime) drives recency sorting, and
duplicate cwds (e.g. from `--session-dir` experiments) keep the most recent.

## Settings (Agents tab)

The plugin uses CtrlX's generic sidecar settings, so the Agents settings
panel works out of the box:

- **Command path** — optional override for the launch command. Empty → the
  sidecar launches bare `pi` (resolved on PATH). Delivered via `apply_settings`
  and used by `command_for_launch`.
- **Auto-run** — when off, `command_for_launch` returns null so CtrlX doesn't
  auto-start pi in project panes.
- **Config Folders** — the default row is `~/.pi/agent` (declared via the
  manifest's `sidecar.default_config_root`); its **Install** writes the bridge
  to `~/.pi/agent/extensions/ctrlx.ts` (global — pi auto-discovers it for
  every project). Add a project folder to install the bridge into that
  project's `.pi/extensions/` instead (per-project install, honored via the
  `install` RPC's `configRoot`; pi loads project-local extensions only after
  the project is trusted).

## Test

```bash
python3 plugins/pi/tests/test_sidecar.py
python3 plugins/omp/tests/test_sidecar.py  # shared resident bridge harness
./scripts/unit-tests.sh -- --filter 'PiWorkflowTranscriptTests|PiSessionsTests'

# Native JSON/TUI/RPC acceptance uses an owned tmux socket, a temporary home,
# and a local fixture model server. No personal provider credentials are used.
CTRLX_PI_TEST_EXECUTABLE=/absolute/path/to/pi \
  python3 plugins/pi/tests/test_native_bridge.py
```

For a live smoke test of the bridge without CtrlX, load it explicitly and
point it at env-provided endpoints:

```bash
CTRLX_INGRESS_SOCK=/tmp/test.sock pi -e pi-bridge/ctrlx.ts
```

## Debugging the bridge

Set `CTRLX_PI_DEBUG=1` in the environment pi runs in. Every event the bridge
sees (and forwards) is logged to
`~/.ctrlx/state/plugins/pi/logs/bridge-debug.log` (override with
`CTRLX_PI_DEBUG_LOG`). The sidecar's own stderr is at
`~/.ctrlx/state/plugins/pi/logs/stderr.log`.

## Layout

```
plugins/pi/
├── plugin.json                  # sidecar manifest (runtime: "sidecar")
├── bin/sidecar                  # Python sidecar (CtrlX ↔ pi)
├── pi-bridge/ctrlx.ts        # pi extension (event bus → ingress bridge)
├── scripts/dev-install.sh       # folder-drop copy installer
├── tests/test_sidecar.py        # standalone sidecar tests
└── README.md
```

## Known limitations / follow-ups

- Pi 1.7 sets its process title to `pi`; the Host detects that process and
  resolves its CLI from the original shell environment. An unresolvable CLI or
  unverified configuration blocks automation instead of invoking `node` as pi.
- A **hard kill** of pi (`SIGKILL`/crash) skips its shutdown handlers, so no
  `session_shutdown` frame is sent and the session lingers in the sidebar until
  CtrlX next reconciles (graceful quit paths are covered).
- The baked OTLP endpoint goes stale if the receiver later binds a different
  port (re-run Install to re-bake).
- No `awaitingPermission`/`awaitingReplies` forms — core pi has no interactive
  gating to surface. If a popular pi extension adds permission prompts with a
  stable event surface, the bridge could forward those too.
- Workflow attachments, image-paste actions, provider logout and pi as an
  Orbie/Orbiter chat engine are not advertised. Pi's native image paste inserts
  file paths rather than Codex-style attachment chips. Extension-only custom
  providers are not loaded by model metadata discovery.
- Lifecycle compatibility is tested against pi 0.80.3; native JSON/TUI/RPC
  acceptance uses pi 1.7.0 with a deterministic local provider. The
  host pipeline itself (ingress → `translate_event` → sidebar state /
  `sessionEnded`, and declared-namespace OTLP → meter) has E2E coverage via the
  echo fixture (`PluginSidecarIngressScenario`,
  `PluginSidecarSessionEndedScenario`, `PluginOTLPTelemetryScenario`).
