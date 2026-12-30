# CtrlX CLI socket API

Read for direct socket clients or JSON response fields. Ordinary CLI usage should
use command `--help`; layout and plugin workflows have separate references.
This API is **not** the sidecar stdio RPC or the hook-ingress socket.

For `notes.*`, `cache.*` and `relay.speedTest`, read
[notes and maintenance](notes-and-maintenance.md). Their errors use `notes_failed`
or `operation_failed`; body-bearing note requests use explicit Host file paths
to keep the socket request small. Note contents are never included in diagnostics.

## Wire protocol

AF_UNIX/SOCK_STREAM; each request/response is one JSON object followed by `\n`.
A connection can carry multiple requests. The CLI normally uses one per call.
Socket selection is `--socket` → `$CTRLX_SOCKET` → the system temp directory's
`ctrlx.sock`. Raw socket clients must supply context themselves; the CLI injects
`pane_id` from `$TMUX_PANE` only for commands that support it.

```json
{"id":"request-1","method":"pane.capture","params":{"pane_id":"%3"}}
```

```json
{"id":"request-1","ok":true,"result":{"content":"pane output\n"}}
```

```json
{"id":"request-1","ok":false,"error":{"code":"not_found","message":"Pane not found"}}
```

Echoed `id` correlates responses. Errors include `not_found`, `invalid_params`,
`method_not_found`, `internal_error`; layout adds `validation_error` and
`session_exists`. Check `ok` and error details, not just presence of stdout.
Transport/validation failures, plugin errors and layout errors may be stderr-only
in CLI JSON mode. `find-emoji --json` is a local array; `edit` emits no envelope.

## Response objects

The CLI API builds these dictionaries with **snake_case** fields (unlike
sidecar `PluginEvent`'s camelCase fields). IDs refer to real local tmux objects.

```json
{
  "session": {"id":"work","name":"work","window_count":1,"is_attached":true},
  "window": {"id":"work:0","index":0,"name":"build","pane_count":1,"is_active":true,"session_id":"work"},
  "pane": {"id":"%3","index":0,"is_active":true,"command":"claude","cwd":"/path/to/project","width":120,"height":40,"window_id":"work:0","has_agent_session":true}
}
```

`pane` also carries optional additive Agent control-plane fields when available:
`plugin_id`, `agent_state` (`idle`/`working`/`waiting`/`unknown`),
`conversation_id`, `control_target`, `yolo_mode`, `permission_mode`,
`has_open_form`, and `progress`. Existing fields remain unchanged.
`system.identify` returns this container; any of its three entries can be null.
Session IDs are session names, window IDs are `session:index`, pane IDs are `%N`.
Pane `command` and `cwd` can be null. Discovery arrays contain the corresponding
objects below, without the surrounding `session`/`window`/`pane` keys.

## Methods

In the tables, `?` marks optional params; **Ack** is `{"ok":true}` inside `result`.
A target is not implicit in the wire protocol: pass `pane_id`/`session_id`/`window_id` as
appropriate. Check `system.capabilities` on the installed host for availability.

### System and discovery

| Method / CLI | Params | Result |
|---|---|---|
| `system.ping` / `ping` | `{}` | `{pong: true}` |
| `system.capabilities` / `capabilities` | `{}` | `{methods: [string]}` |
| `system.identify` / `identify` | `{pane_id?: string}` | `{session, window, pane}` as above |
| `session.list` / `list-rooms` | `{}` | `{sessions: [session]}` |
| `session.current` / `current-room` | `{}` | First attached session; not necessarily the caller's or the UI selection |
| `window.list` / `list-windows` | `{session_id?: string, pane_id?: string}` | `{windows: [window]}` |
| `pane.list` / `list-panes` | `{window_id?: string, pane_id?: string}` | `{panes: [pane]}` |
| `pane.capture` / `capture-pane` | `{pane_id?: string, scrollback?: bool}` | `{content: string}` |

For `window.list`/`window.create`, `session_id` wins over `pane_id`; for
`pane.list`, `window_id` wins over `pane_id`. The CLI falls back to the caller's
pane for these commands. `identify` sends `$TMUX_PANE`; `current-room` sends
no context. `capture-pane` is plain text by default, an envelope with `--json`.
`wait-ready` polls `system.ping` (default timeout 30s, interval 0.2s); it exits
nonzero on timeout rather than sleeping indefinitely.

### Session/window/pane mutations

| Method / CLI | Params | Result |
|---|---|---|
| `session.create` / `new-room` | `{name?: string, path?: string, title?: string, color?: string, if_missing?: bool}` | Session object plus `created: bool` |
| `session.select` / `select-room` | `{session_id: string}` | Ack |
| `session.close` / `close-room` | `{session_id: string}` | Ack |
| `window.create` / `new-window` | `{session_id?: string, pane_id?: string, path?: string, name?: string}` | Window object |
| `window.select` / `select-window` | `{window_id: string}` | Ack |
| `window.set_name` / `rename-window` | `{window_id: string, name: string, sync_agent?: bool, expected_conversation_id?: string, expected_runtime_id?: string}` | `{ok: true, renamed: true, agent_sync?: {...}}` |
| `window.close` / `close-window` | `{window_id: string}` | Ack |
| `pane.split` / `split-pane` | `{pane_id?: string, direction?: string, path?: string, shell?: string, size_fraction?: double}` | New pane object |
| `pane.select` / `select-pane` | `{pane_id: string}` | Ack |
| `pane.set_layout` / `set-layout` | `{target: string, layout: string}` | Ack; `window_id` may replace `target` |
| `pane.resize` / `resize-pane` | `{pane_id?: string, width: int, height: int}` | `{pane_id, width, height}` |
| `pane.processes` / `pane-processes` | `{pane_id?: string, window_id?: string}` | `{window_id, processes: [...]}` |

`if_missing` requires `name`; an existing session returns `created: false`.
Use that flag to avoid creating duplicate panes or rerunning initialization.
Window names must be nonempty. Split directions are left/right/up/down (default
right); `shell` starts that process instead of the default shell.

### Labels and feedback

| Method / CLI | Params | Result |
|---|---|---|
| `session.set_title` / `set-title` | `{title?: string, session_id?: string, pane_id?: string}` | Ack |
| `session.set_color` / `set-color` | `{color?: string, session_id?: string, pane_id?: string}` | Ack |
| `session.set_emoji` / `set-emoji` | `{emoji?: string, session_id?: string, pane_id?: string}` | Ack |
| `session.set_state` / `room-state` | `{state: string, session_id?: string, pane_id?: string}` | `{applied_to: int}` |
| `pane.set_progress` / `set-progress` | `{value: string, pane_id?: string}` | Ack |
| `notification.create` / `notify` | `{title: string, body: string, pane_id?: string, push?: bool}` | Ack |

Title/color/emoji/pinned always affect a whole session. The label CLI verbs
accept `--room` or `--pane` as explicit targets (rejecting `--window`), and
otherwise infer `$TMUX_PANE`. Emoji names/keywords are resolved in the
CLI; the socket receives the glyph. See [workflows](workflows.md) for accepted
values, clearing labels, progress overrides and local versus iOS notifications.

### Input, editor and projects

| Method / CLI | Params | Result |
|---|---|---|
| `input.send_text` / `send` | `{text: string, pane_id?: string, enter?: bool}` | Ack |
| `input.send_key` / `send-key` | `{key: string, pane_id?: string}` | Ack |
| `editor.open` / `edit` | `{pane_id: string, file_path: string}` | Ack after editing finishes; CLI prints nothing |
| `project.list` / `list-projects` | `{}` | `{projects: [project]}` |
| `project.start` / `start-project` | `{path: string, args?: [string], plugin_id?: string}` | Session object |

Text is literal; `enter: true` appends Enter. Named keys: enter/tab/escape/
backspace/delete/up/down/left/right/space. The CLI's `edit` requires `$TMUX_PANE`
and blocks until the user finishes. Prefer an absolute file path.

Projects come from enabled plugins. Each contains `id`, `name`, `path`,
`plugin_id`, and ISO-8601 `last_used` (or null). `project.start` defaults to
`plugin_id: "codex"`; the CLI accepts `--agent <plugin-id>` to override it. Nonempty `args`
replace the plugin's default launch arguments. Missing/non-directory project
paths fail with `not_found`.

### Layouts, environment and plugins

`layout.apply` takes `{config, config_path?, rebuild?, detach?, dry_run?,
lenient?, require_create?}` and returns `{session_name, created, warnings,
planned_actions}`. Use the CLI to parse YAML/JSON and follow [layouts](layouts.md)
for idempotence, dry runs and destructive rebuild behavior.

`system.set_env` (`set-env`) takes `{session_id: string, vars: {NAME: string|null}}` and returns
Ack; null unsets a variable.

### Control-Plane, Operator, Streaming and Remote Methods

- **Agent control (`agent.*`)**: `agent.inspect`, `agent.title.sync`, `agent.model.list`, `agent.model.set` (requires `expected_conversation_id`), `agent.model.shortcuts`, `agent.yolo.get/set`, `agent.hooks.trust`, `agent.mark_handled`, `agent.restart`, `agent.recover`, `agent.handoff.retry`, `agent.form.list/respond`.
- **Operator Workflows & Orbiters**: `workflow.templates/template/list/show/runs/run/invocations/text/approvals/background_result/validate/save/delete/start/pause/resume/renew/remind/end/delete_run/accept_background/decide_approval/attachment.upload/attachment.discard`; `orbiter.list/directory/show/settings/history/draft/prepare/save/set_state/run_now/clear_baseline/send/restore/open/dismiss_suggestion` (mutations require `--revision N` from `orbiter show`, `clear-baseline` also requires `--expected-baseline UUID`) and `orbiter.main.*`.
- **Files, Resources & Host Ops**: `files.tabs/open/close/list/info/repo_info/read/download/save_markdown/upload/upload.stream/search`; `resources.list/agents/open/send_path/authorize/revoke/return_control/close_room`; `host.dashboard`, `host.reconnect`, `app.update.check/install`, `pairing.status/code/unpair`, `license.status`, `feishu.status`, `session.rename`, `session.set_pinned`, `window.move_to_room`, `window.reorder`, `room.tab_layout`, `room.workbench_layout`, `input.paste`, `input.send_raw`, `input.drop_files`, `notes.patch`, `notes.thumbnail`.
- **NDJSON Streaming**: `events.subscribe` (`events`, `wait agent`, `wait workflow`), `terminal.stream` (`stream`), `plugin.logs.stream` (`plugin logs -f`), `files.upload.stream` (`files upload`), and `build.acquire` (`build run`). Handshake includes `"stream": true`; subsequent lines are `{id, event, seq, ts, data}` ending with `event: "stream.end"` (unexpected EOF or non-`completed` end reasons exit non-zero).
- **Swift build queue (`build.*`, local-Host only)**: `build.acquire` (`build run`, in-memory concurrency slot lease with local native execution), `build.release` (exact lease-holder completion report), `build.status`, `build.list`, `build.cancel`, `build.config.get`, `build.config.set` (Tier 3A), and `build.clear_completed` (Tier 3A). `build.acquire` takes `{cwd, workspace_key?, tool?, label?, compiler_jobs?}` (no full command argv), grants immediately or streams `build.granted` / `build.cancel_requested` / `build.cancelled`, and auto-releases on socket EOF. Errors include `lease_holder_only`, `agent_denied`, `operator_only`, `caller_unverified`, `host_shutting_down`, `invalid_params`, and `not_found`.
- **Remote Host Bridge**: Supply `"host": "<pairID>"` (CLI `--host <pairID>`) to forward supported commands over the local Mac's E2EE Viewer connection. Offline Hosts return `host_offline`; unsupported capabilities return `unsupported_on_remote_host`. All remote writes require Tier 3A non-Agent operator authority.

For `plugin.*` prefer the CLI and [plugin workflows](plugins.md), especially the
trust step. These methods have their own mixed-case fields; do not infer their
wire schema from the session tables or from sidecar stdio RPC.
