# CtrlX CLI API Reference

`ctrlx` is a command-line interface for controlling the CtrlX macOS app. It communicates with the app over a Unix domain socket using JSON-RPC, enabling programmatic control of sessions, windows, panes, input, and notifications from scripts or shell environments.

---

## Quick Start

Launch the installed CtrlX app once, then open a new terminal. CtrlX automatically
installs `~/.local/bin/ctrlx` and configures PATH for the current user's zsh, bash
or sh shell, without administrator permission. The CtrlX menu retains manual
installation, reinstallation and removal; removal disables automatic reinstallation. Existing terminal
processes keep their previous PATH until restarted. Zsh completion remains an
optional manual installation.
Use **Reinstall Command Line Tool…** to add zsh completion or retry setup after
automatic installation, without uninstalling first.

```bash
# Check that CtrlX is running
ctrlx ping

# List all tmux sessions
ctrlx list-rooms

# Create a new session and switch to it
ctrlx new-room --name work
ctrlx select-room work

# Send text to the active pane
ctrlx send "echo hello\n"

# Send a desktop notification from a script
ctrlx notify --title "Build done" --body "Tests passed"

# Same notification, also pushed to paired iOS devices
ctrlx notify --title "Build done" --body "Tests passed" --push

# Open a file in the in-app prompt editor (blocks until submitted)
ctrlx edit /tmp/prompt.txt
```

---

## Configuration

### Socket Path Resolution

`ctrlx` connects to the app through a Unix domain socket. The path is resolved in this order:

1. `--socket <path>` flag (highest priority)
2. `$CTRLX_SOCKET` environment variable
3. `$TMPDIR/ctrlx.sock` (fallback for manual use outside a managed session)

Inside CtrlX-managed tmux sessions, `$CTRLX_SOCKET` is set automatically. Scripts running in those sessions do not need any additional configuration.

When a request cannot be written, the CLI reports the native `errno`, its system
description, and the number of bytes sent versus the total request size. It does
not print the request body or automatically replay the request. For diagnosis,
run `ctrlx ping --json` in the same Agent execution environment that failed;
success in a separate terminal does not establish that the Agent's CLI can send.
A partially sent request has an uncertain outcome; do not replay workflow
completion from a different Agent or process identity.

### Output Format

By default, commands print human-readable output. Pass `--json` to receive raw JSON-RPC response objects, which is useful for scripting and piping into `jq`.

```bash
ctrlx list-rooms --json | jq '.result.sessions[].name'
```

---

## Commands

### Agent Workflows

`workflow attachments` returns the files authorized for the current accepted
Agent invocation:

```bash
ctrlx workflow attachments --invocation '<UUID supplied with the task>' --json
```

**JSON-RPC:** `workflow.attachments`, with only `invocationId` (UUID string).
The Host verifies socket process ancestry, the live Agent binding and current
run authorization, then verifies each file's size, format and SHA-256. It checks
the binding and authorization again before returning. The result contains
`invocationId` and `attachments`, whose entries contain `id`, `name`, `mediaType`,
`sha256`, `path` and `readWith`. Paths refer to this Host's imported copies, not
the Viewer's filesystem. Converted files also include `conversion` with
`sourceName`, `sourceSHA256` and `description`. This describes provenance, not
permission to read the retained original. Video samples and their notes must be
read together; the notes identify sampling limits and excluded audio.
Images (PNG/JPEG, up to 20 MiB) must be inspected using
the Agent's image-reading tool; text (UTF-8 plain text/Markdown, up to 2 MiB)
must be read in full. Audio/video require explicit conversion. This command
always prints JSON and permits a response up to 256 KiB within 30 seconds.
It does not grant arbitrary file access or prove that an Agent read the files.
Pausing handoffs retains access for an already accepted, still-running invocation.
Expired, ended, unaccepted and completed invocations cannot read files.
Target overrides and self-reported caller identities are not accepted.

Code, reports and other files stay in the task's working directory. Downstream
Agents read agreed workspace paths. Text results follow the configured
connections; workflow-supplied images use the attachment reader above.

`workflow complete-step --invocation '<UUID supplied with the task>'` calls
JSON-RPC `workflow.completeStep` with only `invocationId`. For an explicitly
completed step it records the completion request; the Host still verifies the
final reply before handoff. For a step configured to complete when the reply ends,
it returns an informational success without changing the run or recording a
completion request. This acknowledgement does not wait for submission-receipt
verification. Repeated calls leave the run unchanged. Caller identity and
live-conversation checks still apply; this does not end or resume a workflow.

`workflow finish` requests completion of the current, explicitly authorized
workflow invocation. Completion conditions are defined in the workflow task or
step instructions; the CLI does not define business criteria. This command
alone does not start a workflow.

```bash
ctrlx workflow finish --invocation '<UUID supplied with the task>' --reason '<completion reason>'
```

**JSON-RPC:** `workflow.finish`, params `invocationId` (UUID string) and `reason`
(nonblank UTF-8 text, maximum 8192 bytes). No other params are accepted. The Host
reads caller identity from the Unix socket and verifies the live Agent process,
conversation and run grant. Claimed process IDs or pane IDs cannot grant access.
The command must originate from the authorized Agent's process tree; ordinary
Viewer commands cannot impersonate that caller.

Success returns `runId`, `invocationId`, `status` and a `message`.
It means the request was saved and new handoffs have stopped. The Agent must still
provide its final answer; completion requires the Host's native result check.
The status is `finishing` unless the workflow was already paused. A paused run
retains the request and final answer without advancing; an operator must continue
it before completion is settled. The command never resumes a paused workflow.
Repeating the same active invocation does not replace its accepted reason.
Expired, ended, superseded or unauthorized invocations return
`workflow_denied`. `--pane`, `--room` (or `--session`) and `--window` overrides are rejected.
The CLI allows 30 seconds for the response and at most 64 KiB of response data;
transport failure is reported without automatically repeating the command.

### Rooms

A Room is the CtrlX workspace that holds terminal, Agent, and resource tabs.
These CLI commands use the existing tmux-backed room target. Scripts may
continue to use `list-sessions`, `new-session`, `select-session`,
`current-session`, `close-session`, `session-state`, and `--session`.
The JSON-RPC methods and response fields keep their original names.

#### `list-rooms`

List all tmux-backed rooms managed by CtrlX.

```bash
ctrlx list-rooms
```

**JSON-RPC**
- Method: `session.list`
- Params: _(none)_
- Response:
```json
{
  "id": "1",
  "ok": true,
  "result": {
    "sessions": [
      { "id": "main", "name": "main", "window_count": 3, "is_attached": true },
      { "id": "work", "name": "work", "window_count": 1, "is_attached": false }
    ]
  }
}
```

---

#### `new-room`

Create a new tmux-backed room. Use `--path` to set the starting directory for the first pane; if omitted, the room opens in the user's home directory. Use `--title` to set the sidebar description and `--color` to set the sidebar dot at creation time so a single command lands the room fully labelled.

```bash
ctrlx new-room
ctrlx new-room --name myproject
ctrlx new-room --name myproject --path /Users/me/code/myproject
ctrlx new-room --name myproject --title "My project" --color blue
```

Valid colors: `red`, `orange`, `yellow`, `green`, `blue`, `purple`, `pink`, `gray`. Aliases `violet` (→ purple), `magenta` (→ pink), and `grey` (→ gray) are accepted; case is ignored.

**JSON-RPC**
- Method: `session.create`
- Params: `{ "name": "myproject", "path": "/Users/me/code/myproject", "title": "My project", "color": "blue" }` _(all optional; `path` defaults to `$HOME`; unknown color names return `invalid_params`)_
- Response:
```json
{
  "id": "2",
  "ok": true,
  "result": { "id": "myproject", "name": "myproject", "window_count": 1, "is_attached": false }
}
```

---

#### `select-room <id>`

Switch the app to a room by ID.

```bash
ctrlx select-room work
```

**JSON-RPC**
- Method: `session.select`
- Params: `{ "session_id": "work" }`
- Response: `{ "ok": true }`

---

#### `current-room`

Show the first attached tmux-backed room.

```bash
ctrlx current-room
```

**JSON-RPC**
- Method: `session.current`
- Params: _(none)_
- Response:
```json
{
  "id": "3",
  "ok": true,
  "result": { "id": "main", "name": "main", "window_count": 2, "is_attached": true }
}
```

---

#### `close-room <id>`

Close a room and all its windows.

```bash
ctrlx close-room work
```

**JSON-RPC**
- Method: `session.close`
- Params: `{ "session_id": "work" }`
- Response: `{ "ok": true }`

---

#### `set-title <text>`

Set or clear the sidebar title for a room. The title is persisted as the `@ctrlx-description` tmux user option so it survives an app restart. Pass an empty string to clear.

Titles always apply at room scope — every window in the room shows the same title. To rename the tab label of a single window, use [`rename-window`](#rename-window-id-name) instead.

```bash
ctrlx set-title "Workers" --room work    # explicit room
ctrlx set-title "Builds"                    # current pane's room via $TMUX_PANE
ctrlx set-title ""                          # clear
```

**JSON-RPC**
- Method: `session.set_title`
- Params: `{ "title"?: string, "session_id"?: string, "pane_id"?: string }` _(omit or pass empty `title` to clear; `pane_id` is used to look up the calling pane's room and is sent automatically from `$TMUX_PANE` when no flag is given)_
- Response: `{ "ok": true }`

---

#### `set-color <color>`

Set or clear the sidebar dot for a room. The choice is persisted as the `@ctrlx-color` tmux user option so it survives an app restart. Pass `none` (or an empty string) to clear.

Like `set-title`, colors always apply at room scope.

```bash
ctrlx set-color blue --room work          # explicit room
ctrlx set-color purple                       # current pane's room via $TMUX_PANE
ctrlx set-color none                         # clear
```

Valid colors: `red`, `orange`, `yellow`, `green`, `blue`, `purple`, `pink`, `gray` (plus the `violet`/`magenta`/`grey` aliases accepted by `new-room --color`).

**JSON-RPC**
- Method: `session.set_color`
- Params: `{ "color": string, "session_id"?: string, "pane_id"?: string }` _(empty `color` clears; unknown colors return `invalid_params`)_
- Response: `{ "ok": true }`

---

#### `set-emoji <emoji-or-name>`

Set or clear the sidebar emoji icon for a room. The choice is persisted as the `@ctrlx-emoji` tmux user option so it survives an app restart. Pass `none` (or an empty string) to clear.

Like `set-title` and `set-color`, emoji icons always apply at room scope. The argument accepts either an emoji character directly (`"🚀"`, `"🐛"`) or a Unicode name / description (`rocket`, `bug`, `"smiling face heart"`). Name lookup uses `Unicode.Scalar.Properties.name` locally — an exact match short-circuits to a single result, ambiguous queries print the candidate glyphs with their names and exit non-zero so you can rerun with a more specific phrase. Use `find-emoji` to browse matches without committing. Input that's neither an emoji nor a recognised Unicode name is rejected with a validation error so arbitrary text doesn't get persisted.

```bash
ctrlx set-emoji "🚀" --room work          # literal emoji character
ctrlx set-emoji rocket --room work        # same — looked up by Unicode name
ctrlx set-emoji "smiling face heart"         # any word-set substring of a Unicode name works
ctrlx set-emoji "🐛"                         # current pane's room via $TMUX_PANE
ctrlx set-emoji none                         # clear
```

**JSON-RPC**
- Method: `session.set_emoji`
- Params: `{ "emoji": string, "session_id"?: string, "pane_id"?: string }` _(empty `emoji` clears)_
- Response: `{ "ok": true }`

---

#### `find-emoji <query>`

Search the Unicode emoji database by name and print one match per line as `<glyph>  <name>`. Every whitespace-separated word in the query must appear in the candidate's name (case-insensitive); results are sorted shortest-name-first so the most canonical candidate floats to the top. Pure local lookup — this command does not contact the relay or tmux, so it works even when CtrlX isn't running.

```bash
ctrlx find-emoji rocket
ctrlx find-emoji "smiling face"
ctrlx find-emoji heart --json
```

With `--json` the output is a JSON array of `{ "emoji", "name" }` entries. An empty match set is `[]` with exit 0 (so scripts can pipe through `jq`); the human-readable mode exits 1 with a stderr message instead so shell branches like `if ctrlx find-emoji foo > /dev/null` work the way you'd expect.

**JSON-RPC**: this command is CLI-only — no JSON-RPC method, since name lookup happens entirely in the CLI process.

---

#### `room-state <state>`

Override the state indicator the sidebar shows for a room (working spinner, idle moon, or the orange "needs attention" bell), independent of what the coding agent reports. Unlike `set-color`/`set-emoji` this is a **transient** override — it is *not* persisted to tmux and stays in place only until it's cleared (`clear`) or an agent plugin reports a fresh state for the same pane, at which point the plugin wins. Target with `--room` to apply it to every pane in that room, or `--pane` for a single pane; with neither flag it marks just the calling pane (via `$TMUX_PANE`). The sidebar aggregates the override across a room's panes either way, so a single-pane mark still flips the room's row.

The sidebar's right-click (macOS) / long-press (iOS) **"Set State"** context menu is the GUI equivalent — it drives the same override (issue #695), with the current state checked and an "Automatic" entry to clear it.

```bash
ctrlx room-state working --room work    # explicit room
ctrlx room-state waiting                    # current pane's room via $TMUX_PANE
ctrlx room-state clear                       # revert to the agent-driven state
```

Valid states: `working`, `idle`, `waiting`, `clear`. Aliases: `waiting-for-input`/`attention` (→ waiting), `none` (→ clear).

**JSON-RPC**
- Method: `session.set_state`
- Params: `{ "state": "working"|"idle"|"waiting"|"clear", "session_id"?: string, "pane_id"?: string }` _(unknown states return an error)_
- Response: `{ "applied_to": int }`

---

### Windows

#### `list-windows`

List windows in the current room, or a specific room with `--room`.

```bash
ctrlx list-windows
ctrlx list-windows --room work
```

**JSON-RPC**
- Method: `window.list`
- Params: `{ "session_id": "work" }` _(session_id is optional)_
- Response:
```json
{
  "id": "4",
  "ok": true,
  "result": {
    "windows": [
      { "id": "main:0", "index": 0, "name": "editor", "pane_count": 2, "is_active": true, "session_id": "main" },
      { "id": "main:1", "index": 1, "name": "server", "pane_count": 1, "is_active": false, "session_id": "main" }
    ]
  }
}
```

---

#### `new-window`

Create a new window in the current room, or a specific room with `--room`. Use `--path` to set the starting directory for the new window; if omitted, it opens in the user's home directory. Use `--name` to set the tmux window name (tab label) — without it, the daemon auto-generates `terminal N`. To change the tab label later, use [`rename-window`](#rename-window-id-name).

```bash
ctrlx new-window
ctrlx new-window --room work
ctrlx new-window --room work --path /Users/me/code/work
ctrlx new-window --name editor
```

**JSON-RPC**
- Method: `window.create`
- Params: `{ "session_id": "work", "path": "/Users/me/code/work", "name": "editor" }` _(all optional; `path` defaults to `$HOME`)_
- Response:
```json
{
  "id": "5",
  "ok": true,
  "result": { "id": "work:1", "index": 1, "name": "bash", "pane_count": 1, "is_active": false, "session_id": "work" }
}
```

---

#### `select-window <id>`

Switch to a window by ID.

```bash
ctrlx select-window main:1
```

**JSON-RPC**
- Method: `window.select`
- Params: `{ "window_id": "main:1" }`
- Response: `{ "ok": true }`

---

#### `rename-window <id> <name>`

Set a window's tmux name (the tab label). The only window-scoped CLI mutation — for the room-wide sidebar title, use [`set-title`](#set-title-text). Empty names are rejected.

Under the hood this calls `tmux rename-window`, which also disables tmux's automatic-rename for that window so the tab stops tracking the running command.

```bash
ctrlx rename-window work:1 logs
```

**JSON-RPC**
- Method: `window.set_name`
- Params: `{ "window_id": "work:1", "name": "logs" }`
- Response: `{ "ok": true }`

---

#### `close-window <id>`

Close a window and all its panes.

```bash
ctrlx close-window main:1
```

**JSON-RPC**
- Method: `window.close`
- Params: `{ "window_id": "main:1" }`
- Response: `{ "ok": true }`

---

### Panes

#### `list-panes`

List panes in the current window, or a specific window with `--window`.

```bash
ctrlx list-panes
ctrlx list-panes --window main:0
```

**JSON-RPC**
- Method: `pane.list`
- Params: `{ "window_id": "main:0" }` _(window_id is optional)_
- Response:
```json
{
  "id": "6",
  "ok": true,
  "result": {
    "panes": [
      {
        "id": "%3", "index": 0, "isActive": true,
        "command": "claude", "cwd": "/Users/me/project",
        "width": 220, "height": 50,
        "window_id": "main:0", "has_agent_session": true
      }
    ]
  }
}
```

---

#### `split-pane [direction]`

Split the current pane. Direction is `left`, `right`, `up`, or `down` (default: `right`). Use `--pane` to target a specific pane. Use `--path` to set the starting directory for the new pane; if omitted, it opens in the user's home directory. Use `--shell` to run a custom shell or command as the new pane's process instead of the default shell — useful for spinning up a fish, nushell, or bespoke command pane.

```bash
ctrlx split-pane
ctrlx split-pane down
ctrlx split-pane right --pane %3
ctrlx split-pane down --path /Users/me/code/work
ctrlx split-pane right --shell /opt/homebrew/bin/fish
```

**JSON-RPC**
- Method: `pane.split`
- Params: `{ "direction": "down", "pane_id": "%3", "path": "/Users/me/code/work", "shell": "/bin/fish" }` _(all optional; `path` defaults to `$HOME`)_
- Response:
```json
{
  "id": "7",
  "ok": true,
  "result": {
    "id": "%6", "index": 1, "isActive": false,
    "command": "bash", "cwd": "/Users/me/project",
    "width": 220, "height": 24,
    "window_id": "main:0", "has_agent_session": false
  }
}
```

---

#### `select-pane <id>`

Focus a pane by its tmux pane ID.

```bash
ctrlx select-pane %3
```

**JSON-RPC**
- Method: `pane.select`
- Params: `{ "pane_id": "%3" }`
- Response: `{ "ok": true }`

---

#### `set-progress <value>`

Set or clear the per-pane sidebar progress bar that the host normally derives from `OSC 9;4` terminal sequences. The override syncs through the same path the OSC reader uses, so every connected viewer (host sidebar, Mac viewer, iOS) sees the same bar.

CLI and OSC updates share `PaneState.progress` and last-write-wins each other — a script can set the bar before kicking off a task, and a subsequent `OSC 9;4` sequence emitted by the running program replaces it (and vice versa).

```bash
ctrlx set-progress 50                  # 50% determinate (blue)
ctrlx set-progress 75 --pane %3        # explicit pane target
ctrlx set-progress indeterminate       # animated blue scanner (no specific %)
ctrlx set-progress warning             # full yellow warning bar
ctrlx set-progress error               # full red error bar
ctrlx set-progress clear               # remove the bar (alias: none, "")
```

Accepted values: `0`–`100` (with or without a trailing `%`), `indeterminate`, `warning`, `error`, `clear` / `none` / empty string.

**JSON-RPC**
- Method: `pane.set_progress`
- Params: `{ "value": "50", "pane_id": "%3" }` _(pane_id is optional; the CLI fills it from `$TMUX_PANE` when no `--pane` flag is given)_
- Response: `{ "ok": true }`

This value can also be set declaratively inside `ctrlx apply` YAML — set `progress: 50` (or `progress: warning`, `progress: indeterminate`) on a pane spec to apply the value at session-creation time. Re-applying syncs the value (and clearing the field clears the bar).

---

### Input

#### `send <text>`

Send text to the active pane, or a specific pane with `--pane`. The text is sent as-is — include `\n` for a newline (Enter).

```bash
ctrlx send "ls -la\n"
ctrlx send "hello" --pane %5
```

**JSON-RPC**
- Method: `input.send_text`
- Params: `{ "text": "ls -la\n", "pane_id": "%5" }` _(pane_id is optional)_
- Response: `{ "ok": true }`

---

#### `send-key <key>`

Send a named key press to the active pane, or a specific pane with `--pane`.

Supported keys: `enter`, `tab`, `escape`, `backspace`, `delete`, `up`, `down`, `left`, `right`, `space`

```bash
ctrlx send-key enter
ctrlx send-key escape --pane %3
```

**JSON-RPC**
- Method: `input.send_key`
- Params: `{ "key": "enter", "pane_id": "%3" }` _(pane_id is optional)_
- Response: `{ "ok": true }`

---

### Notifications

#### `notify`

Send a desktop notification through CtrlX's notification system. Notifications appear identically to terminal-triggered ones. If `$TMUX_PANE` is set, the notification includes pane context so tapping it navigates to that pane.

Pass `--push` to also forward the notification to every paired iOS viewer through the relay server. This reuses the encrypted APNs pipeline used by Agent plugin events, whether or not the iOS viewer is connected. Without `--push` the notification stays local to macOS Notification Center.

```bash
ctrlx notify --title "Deploy done" --body "Production updated successfully"
ctrlx notify --title "Build green" --body "All checks passed" --push
```

**JSON-RPC**
- Method: `notification.create`
- Params: `{ "title": "Deploy done", "body": "Production updated successfully", "push": true }` _(`push` is optional)_
- Response: `{ "ok": true }`

---

### Layouts

#### `apply <file>`

Build a tmux session from a declarative YAML or JSON layout file. Idempotent by default — re-applying selects an existing session instead of duplicating it. The schema is a strict superset of [tmuxp](https://tmuxp.git-pull.com)'s YAML; existing tmuxp configs work without modification.

```bash
ctrlx apply workers.yml
ctrlx apply ~/projects/foo --rebuild       # close-then-build
ctrlx apply layout.yml --detach            # don't switch
ctrlx apply layout.yml --dry-run           # parse + plan, no tmux
ctrlx apply layout.yml --lenient           # warn on unknown keys
ctrlx apply layout.yml --require-create    # exit 3 if session exists
ctrlx apply -                              # read from stdin
envsubst < layout.tmpl.yml | ctrlx apply -
```

When the file argument is a directory, ctrlx looks for `.ctrlx.yaml`, `.ctrlx.yml`, `.tmuxp.yaml`, `.tmuxp.yml` (in that order).

**Exit codes**
- `0` — applied (built or selected)
- `1` — generic failure (parse error, RPC failure)
- `2` — validation error (schema invalid, unknown required field)
- `3` — already exists, in `--require-create` mode

**File format**

```yaml
session_name: workers           # required
description: "Worker scripts"   # sidebar description (CtrlX extension)
color: blue                     # sidebar dot color (CtrlX extension); omit or "" to leave unset
start_directory: ~/code         # default cwd; relative resolves against the file's dir
environment:                    # tmux set-environment for the session
  FOO: bar
shell_command_before:           # commands prepended to every pane (string or array)
  - source ~/.env
before_script: ./bootstrap.sh   # ran once before the session is created (cold start only)
options: {}                     # tmux session options — passed through
suppress_history: true          # default for all panes; prefix sent commands with " "
windows:
  - window_name: editor         # also accepted: `name`
    layout: main-vertical
    focus: true
    options: {}
    panes:
      - vim                     # bare string = shell_command
      - shell_command: ["tail -f log"]
        start_directory: ./logs
        progress: 50            # CtrlX extension; 0-100, indeterminate, warning, error, or clear
      - claude:                 # CtrlX extension
          project: ~/code/foo
          args: ["--resume"]
on_create:                      # cold-start hooks (run once)
  - "echo bootstrap >> /tmp/log"
on_apply:                       # always-run hooks
  - "ctrlx notify --title workers --body 'ready'"
```

Variable expansion: every string-valued field is run through a `${VAR}` / `$VAR` expander. `${VAR:-default}` provides inline defaults. No command substitution, no ERB.

**JSON-RPC**
- Method: `layout.apply`
- Params: `{ "config": <parsed YAML/JSON>, "rebuild": false, "detach": false, "dry_run": false, "lenient": false, "require_create": false, "config_path": "/abs/path/to/file.yaml" }`
- Response:
```json
{
  "id": "10",
  "ok": true,
  "result": {
    "session_name": "workers",
    "created": true,
    "warnings": [],
    "planned_actions": ["session.create name=workers path=$HOME", "..."]
  }
}
```

---

### Plugins

Manage sidecar plugins installed in CtrlX. For the full plugin authoring contract (manifest schema, sidecar API, lifecycle hooks) see [`docs/plugins/sidecar-authoring.md`](plugins/sidecar-authoring.md).

#### `plugin list`

List all installed plugins with their ID, display name, version, and enabled/disabled state.

```bash
ctrlx plugin list
ctrlx plugin list --json
```

---

#### `plugin info <id>`

Show detailed metadata for an installed plugin (manifest fields, bundle path, enabled state).

```bash
ctrlx plugin info com.example.hello
```

---

#### `plugin install <https-url> [--yes]` / `plugin install --zip <path> [--yes]`

Install a sidecar plugin from either a remote HTTPS manifest URL **or** a local `.zip` bundle (`--zip`, whose archive root holds `plugin.json` + the executable). Either way a trust confirmation prompt is shown first; pass `--yes` to skip it (non-interactive / scripted installs). Exactly one of `<url>` or `--zip` must be given. A `--zip` path is resolved relative to your current directory (and `~` is expanded). A zip install carries no remote URL or SHA-256 — integrity pinning is moot for a local file you chose.

```bash
ctrlx plugin install https://example.com/plugin.json
ctrlx plugin install https://example.com/plugin.json --yes
ctrlx plugin install --zip ./my-agent.zip
ctrlx plugin install --zip ~/Downloads/my-agent.zip --yes
```

---

#### `plugin remove <id> [--keep-state|--delete-state]`

Uninstall a plugin by ID. By default the plugin's persistent state directory is preserved so a future reinstall can pick up where it left off. Pass `--delete-state` to also wipe the state directory, or `--keep-state` to make the intent explicit.

```bash
ctrlx plugin remove com.example.hello
ctrlx plugin remove com.example.hello --delete-state
```

---

#### `plugin update [<id>] [--apply]`

Check whether installed plugins have newer versions available. Without `<id>`, checks all plugins. Prints a summary of available updates. Pass `--apply` to download and apply the updates immediately.

```bash
ctrlx plugin update
ctrlx plugin update com.example.hello
ctrlx plugin update --apply
```

---

#### `plugin enable <id>`

Enable a previously disabled plugin. The sidecar process is (re)started immediately.

```bash
ctrlx plugin enable com.example.hello
```

---

#### `plugin disable <id>`

Disable a plugin without uninstalling it. The sidecar process is stopped; state is preserved.

```bash
ctrlx plugin disable com.example.hello
```

---

#### `plugin logs <id>`

Stream or print recent log output from a plugin's sidecar process.

```bash
ctrlx plugin logs com.example.hello
```

---

#### `plugin call <id> <method> [<json-params>]`

Send a one-shot JSON-RPC call to a running plugin sidecar and print the response. Useful for manual testing and debugging.

```bash
ctrlx plugin call com.example.hello greet '{"name":"world"}'
```

---

### Editor

#### `edit <file>`

Open a file in CtrlX's in-app prompt editor. The command blocks until the user submits or cancels in the app, then exits with the result. The calling pane is detected automatically from `$TMUX_PANE`.

This command is used as the `$VISUAL` editor inside CtrlX-managed sessions, enabling Claude Code's prompt editing flow.

```bash
ctrlx edit /tmp/my-prompt.txt
```

**JSON-RPC**
- Method: `editor.open`
- Params: `{ "pane_id": "%3", "file_path": "/tmp/my-prompt.txt" }`
- Response: `{ "ok": true }` _(sent when editing completes)_

---

### Utility

#### `ping`

Check whether CtrlX is running and the socket is reachable.
Fails after at most five seconds if communication cannot complete.

```bash
ctrlx ping
```

**JSON-RPC**
- Method: `system.ping`
- Params: _(none)_
- Response: `{ "pong": true }`

`ctrlx wait-ready --timeout 30 --interval 0.2` polls until ready. Its timeout is
the total budget, including connection/response waits and pauses; each probe has
at most one second. Both options require finite positive seconds. Only this
read-only readiness probe retries; browser actions are never replayed.

---

#### `capabilities`

List all JSON-RPC methods supported by the running app version.

```bash
ctrlx capabilities
ctrlx capabilities --json | jq '.result.methods[]'
```

**JSON-RPC**
- Method: `system.capabilities`
- Params: _(none)_
- Response:
```json
{
  "id": "8",
  "ok": true,
  "result": {
    "methods": [
      "session.list", "session.create", "session.select", "session.current", "session.close",
      "session.set_state", "session.set_title", "session.set_color",
      "window.list", "window.create", "window.select", "window.close", "window.set_name",
      "pane.list", "pane.split", "pane.select", "pane.capture", "pane.set_layout", "pane.set_progress",
      "input.send_text", "input.send_key",
      "notification.create",
      "editor.open",
      "system.ping", "system.capabilities", "system.identify", "system.set_env",
      "project.list", "project.start",
      "layout.apply"
    ]
  }
}
```

---

#### `system.set_env` (RPC-only)

Set or unset session-scoped tmux environment variables. New shells spawned in the session inherit the values; already-running panes keep their existing environment. Used internally by `ctrlx apply` to honor the `environment:` block in a layout config.

**JSON-RPC**
- Method: `system.set_env`
- Params: `{ "session_id": "workers", "vars": { "FOO": "bar", "OLD": null } }` _(value `null` unsets the variable)_
- Response: `{ "ok": true }`

---

#### `pane.set_layout` (RPC-only)

Apply a tmux layout (preset name or hex layout string) to a window. Used internally by `ctrlx apply` for `windows[].layout:` but also useful for scripted retiling.

**JSON-RPC**
- Method: `pane.set_layout`
- Params: `{ "target": "workers:0", "layout": "main-vertical" }`
- Response: `{ "ok": true }`

---

#### `identify`

Show the session, window, and pane context of the calling process. Uses `$TMUX_PANE` to determine context. Useful for scripts that need to know where they are running.
Communication has a five-second deadline. Interactive commands such as
`editor.open` retain their unbounded wait for user input.

```bash
ctrlx identify
```

**JSON-RPC**
- Method: `system.identify`
- Params: _(none)_
- Response:
```json
{
  "id": "9",
  "ok": true,
  "result": {
    "session": { "id": "main", "name": "main", "window_count": 2, "is_attached": true },
    "window":  { "id": "main:0", "index": 0, "name": "editor", "pane_count": 2, "is_active": true, "session_id": "main" },
    "pane":    { "id": "%3", "index": 0, "is_active": true, "command": "claude", "cwd": "/Users/me/project", "width": 220, "height": 50, "window_id": "main:0", "has_agent_session": true }
  }
}
```

---

## Global Options

| Option | Description |
|--------|-------------|
| `--socket <path>` | Override the socket path (takes priority over `$CTRLX_SOCKET` and the default fallback) |
| `--json` | Print the raw JSON-RPC response instead of formatted output |
| `--pane <id>` | Target a specific pane by tmux pane ID (e.g. `%3`). Overrides the active pane for input commands |
| `--room <id>` | Target a specific room. Used by `list-windows`, `new-window`, `set-title`, `set-color`, `set-emoji` |
| `--window <id>` | Target a specific window. Used by `list-panes` |
| `--path <dir>` | Starting directory for `new-room`, `new-window`, and `split-pane`. Defaults to `$HOME` when omitted. |
| `--name <name>` | tmux window name (tab label) for `new-window`. Without it, the daemon auto-generates `terminal N`. |
| `--shell <cmd>` | Run this command/shell as the new pane's process for `split-pane`. |

---

## Wire Protocol

`ctrlx` communicates with the app using newline-delimited JSON-RPC over a Unix domain socket (`AF_UNIX, SOCK_STREAM`). Each message is a single JSON object followed by `\n`. Connections are persistent — multiple requests can be sent over a single connection.

Requests may arrive in multiple writes, including after a delay following
connection. The Host waits for the terminating newline before decoding or
dispatching a request. Disconnecting before that newline discards the incomplete
request without executing it.

### Request

```json
{ "id": "unique-id", "method": "session.list", "params": {} }
```

- `id` — arbitrary string, echoed in the response for correlation
- `method` — dot-separated `domain.action` string
- `params` — object with method-specific fields (may be empty `{}`)

### Success Response

```json
{ "id": "unique-id", "ok": true, "result": { ... } }
```

### Error Response

```json
{
  "id": "unique-id",
  "ok": false,
  "error": { "code": "not_found", "message": "Session 'foo' not found" }
}
```

### Method Naming

Methods follow a `domain.action` convention:

| Prefix | Domain |
|--------|--------|
| `session.*` | Session management |
| `window.*` | Window management |
| `pane.*` | Pane management |
| `input.*` | Text and key input |
| `notification.*` | Desktop notifications |
| `editor.*` | Prompt editor |
| `system.*` | Utility / introspection |

---

## Error Codes

| Code | Meaning |
|------|---------|
| `not_found` | The requested resource (session, window, pane) does not exist |
| `invalid_params` | A required parameter is missing or has an invalid value |
| `method_not_found` | The requested method string is not recognized |
| `validation_error` | `layout.apply` config failed schema validation (CLI maps to exit 2) |
| `session_exists` | `layout.apply` was called with `require_create` and the session already exists (CLI maps to exit 3) |
| `internal_error` | An unexpected error occurred inside the app |


## Local Orbie management

The enabled Orbie process manages this Host's Agents and Workflow runs over the
local API socket. OS peer runtime and native conversation are verified for every
request. Caller identity overrides are rejected. `system.capabilities` advertises
all installed methods, including the separate `workflow.completeStep` participant
command.

Read the shared [Orbie operations](../../../../plugin/ctrlx/skills/ctrlx-cli/references/orbie.md)
for examples and result semantics. `ctrlx orbie --help` lists commands supported by
the installed CLI. Delegate execution even for small tasks. The Host can request
one read-only review of the receipts while the original request is current.
Vocabulary changes require a verified built-in Orbiter result. The direct
`orbie.vocabulary.apply` method has been retired.

| Commands under `ctrlx orbie` | Wire methods | Parameters |
| --- | --- | --- |
| `tabs list` | `orbie.tabs.list` | optional exact `room` name, `limit` (default 12, max 50), `offset`. Returns one entry per local Agent pane (including `inOrbieRoom`, cached `modelSelection` when observed, and `gitWorktreePath`/`gitBranch` when the pane directory matches the live working directory), including unassociated tabs, excluding Orbie. Follow `nextOffset` |
| `tabs content ID` | `orbie.tabs.content` | listed `id`, `conversationID`, `runtimeID`, optional exclusive `before` UUID, `limit` (default 6, max 12). Returns public turns in chronological order, latest page first. Follow `olderPageBeforeID` and check `syncing`, `issue` and per-turn `truncated` |
| `agents pending` | `orbie.agents.pending` | optional `limit` (default 8, max 12) and `offset`. Returns unfinished `delegations` newest parent first with `parentMessageID`, `messageID`, Agent `id` (null before binding), `summary` and page-level `nextOffset`. Verify outcomes with receipts or history |
| `agents delegate` | `orbie.agents.delegate` | current accepted `parentMessageID`, stable `requestID`, `directory`, `text`, optional `notify` (default false), `summarize` (default true, CLI `--no-summarize` to opt out). Supply either `id`, `conversationID`, `runtimeID` and optional `sourceMessageID`, or `title`, `pluginID`, optional `providerID` and optional `model`/`effort` (validated against the Host catalog; `effort` requires `model`). New launches reject Orbie's own role directory |
| `engines` | `orbie.engines` | optional `includeModels` (`--models`), `pluginID`, `providerID` (requires `pluginID`), `refresh` (`--refresh`, implies `includeModels`); returns Host `hostID`, `homeDirectory`, `botVersion`, `workflowResultVersion`, `modelLaunchVersion`, and per-engine readiness (`autoRun`, `cliAvailable`, `cliVersion`, `launchIssue`, `supportsModelSelection`), `account` quota summary, Providers (with custom defaults) and `models`/`efforts` |
| `vocabulary preset` | `orbie.vocabulary.preset` | none; bundled Vocabulary Orbiter instructions and input example |
| `vocabulary collect --file JSON` | `orbie.vocabulary.collect` | `requestID`, `messageID`, `pluginID`, optional `providerID`, structured `input` |
| `vocabulary apply-result` | `orbie.vocabulary.applyResult` | preset Orbiter `id`, original `messageID`; requires verified success |
| `vocabulary show` | `orbie.vocabulary.show` | none; returns validated personal words and provenance |
| `vocabulary snapshot` | `orbie.vocabulary.snapshot` | optional absolute project `directory`; next-recording terms and alias hints |
| `agents list/discover` | `orbie.agents.list/discover` | `query`, `limit`, `offset`, `since` only for list. Discover includes ordinary local Agents, `room`, `customDescription`, `inOrbieRoom`, `gitWorktreePath`/`gitBranch` (when pane directory matches `project`), terminal `state`, optional `availability` issue (pending message or workflow), cached `modelSelection`, `project`, live identity and `target` |
| `agents show` | `orbie.agents.show` | `id` |
| `agents create` | `orbie.agents.create` | `requestID`, `title`, `directory`, `goal`, `pluginID`, optional `providerID`, optional validated `model`/`effort` (`effort` requires `model`). New launches reject Orbie's own role directory |
| `agents fork ID` | `orbie.agents.fork` | Stable `requestID`, `title`, `directory` matching `project` and source `id`, `runtimeID`, `conversationID` from discover. Creates a separate Orbiter in that directory with inherited configuration. Returns `id`, `requestID` and `sent: false` |
| `agents associate` | `orbie.agents.associate` | `id`, `conversationID`, `runtimeID` |
| `agents send` | `orbie.agents.send` | `id`, `conversationID`, `runtimeID`, `messageID`, `text` |
| `agents receipt` | `orbie.agents.receipt` | `id`, `messageID` from an Orbiter or a tracked project Agent delegation |
| `agents history` | `orbie.agents.history` | `id`, optional `endingAt`, `limit` |
| `agents restore/open` | `orbie.agents.restore/open` | `id` |
| `agents stop-waiting` | `orbie.agents.stopWaiting` | Same scope as receipt. Stops observation only |
| `workflows list` | `orbie.workflows.list` | `query`, `limit`, `offset`, `since`, `tag`. Returns user-saved definitions followed by the 8 read-only built-in preset configurations (`isBuiltIn: true`, `scenarioID`) |
| `workflows show/run` | `orbie.workflows.show/run` | `id` (saved or built-in definition / run respectively). `show` accepts optional built-in preset options (`commit`, `acceptance`, `publish`, `requiresArtifacts` or `presetOptions`) to inspect expanded roles (including deterministic QA role ID) before starting. `run` returns round-1 pre-loop baseline results and final-round results with `nodeID`, `nodeName`, `roleName` and `round` |
| `workflows runs` | `orbie.workflows.runs` | optional definition `id`, `roomID` (`--room-id`), `query`, `limit`, `offset`, `since` |
| `workflows validate/save` | `orbie.workflows.validate/save` | `definition` JSON (Room-agnostic, supports optional workflow-level `workingDirectory`); save accepts expected `revision` and optional boolean `clearWorkingDirectory` (`--clear-working-directory`). Rejects built-in preset IDs/`isBuiltIn: true` and `agentLaunchSpecs` resolving to Orbie's role directory |
| `workflows start` | `orbie.workflows.start` | definition `id`, `revision`, `requestID`, `expiresAt` (ISO-8601), required `roomID` (`--room-id`) owning the run, optional `initialInput`, `roleBindings`, `roleLaunchSpecs` (supports Fresh/Fork mode and `autoRecycle`), `notify`, and built-in preset options `commit` (`--commit`), `acceptance` (`--acceptance`, adds QA role + Design/Verify test cases + `return-to-loop` on development presets), `publish` (`--publish`), `requiresArtifacts` (`--no-artifacts`), `maximumRounds` (`--max-rounds N`, looping built-in presets only, 1…2147483647, per-run). All participating Agents must belong to the Room and share the same working directory on each Host. New starts reject `agentLaunchSpecs`/`roleLaunchSpecs` whose final directory resolves to Orbie's role directory (existing `requestID` retries remain idempotent) |
| `workflows pause/end` | `orbie.workflows.pause/end` | run `id`, `revision` |
| `workflows resume` | `orbie.workflows.resume` | run `id`, `revision`, optional `expiresAt` |

Workflow definitions retain the 128 KiB model limit. `workflows show` and
`agents list` accept up to 1 MiB per CLI response, including JSON escaping and
the response envelope. All registered Orbie
methods receive kernel peer evidence at the socket boundary.

Agent and Workflow lists default to 8 entries, accept 1–12, and return `nextOffset`. Queries are at
most 256 UTF-8 bytes, tags 32 bytes. Agent list is restricted to associations and filters by title,
project or duties. Discover supplies local candidates and filters by title, directory, Room name or
custom description.
For an existing worker, pass the exact `id`, `conversationID` and `runtimeID`
from `agents discover` to `agents delegate`, with `project` as `directory`.
This also works for `associated: false`. The Agent stays in its current Room
and remains outside Orbiters. Retain the returned `id` and `messageID` for
receipt lookup even after the project tab closes. This grants no access to
other message receipts. Only explicit `agents associate` adds an existing
Agent to Orbiters. Manual `agents send`, `show`, `history`, `restore` and `open`
still require association.
Saved `agents history` uses `olderPageEndID`. Only these saved messages supply
`sourceMessageID`. Native tab cursors cannot authorize writes. Names/paths,
message summaries and answers are bounded; inspect truncation flags. Show separates
latest delivery state from latest confirmed result. A ready terminal is not task
completion. Uncertain deliveries must be reconciled, never blindly replaced.

For a ready new Codex Orbiter only, `agents send --conversation-id ''` may use the
empty conversation returned by `show`, together with that process's exact runtime
ID. The shared writer still verifies the current process, pane and empty input;
only its native submission receipt binds the actual conversation. An established
conversation or association requires its native ID. Retry the original message
ID and unchanged payload after a lost response; it never resubmits terminal input.

Vocabulary batches use `sourceID`, `kind` (`explicitCollection`,
`confirmedCorrection`, `acceptanceTest`), optional absolute `projectDirectory`,
and `words` containing `term`, `originalTerms`, `aliases`. Only explicitly
collected words are allowed; synthetic trials retain `acceptanceTest` provenance.
The Host merges case-insensitively within each project, preserves source spellings,
rejects alias conflicts and atomically saves `~/.ctrlx/agents/main/vocabulary.json`.
Repeating the same source/batch is idempotent. Limits are 32 KB and 64 proposed
words per batch, 64 characters per spelling, 8 aliases and 32 sources per word,
512 saved words and 512 KiB total. `snapshot` uses the same shared selector as
recording startup (at most 100 canonical terms). Each recording freezes those
terms and alias hints through recognition and correction; updates apply next
time. There is no unconditional replacement, automatic mining or cross-device
vocabulary sync.

Delegated collection uses the built-in `vocabulary` preset. `collect` accepts
`input` with `sourceID`, optional `kind` (default `explicitCollection`), optional
absolute `projectDirectory`, 1–64 explicit `terms`, and optional confirmed
`aliases` mapping original spelling to canonical spelling. Input is bounded to
32 KB; alias keys must occur among the terms and mappings must be direct.
The Host fixes the title, private workspace, instructions and first message,
persists the preset version/input/message UUID, and prepares `AGENTS.md`,
`CLAUDE.md`, `INPUT.json` and the normal context file. It never forks a source.
Ordinary create/send behavior is unchanged.

`collect` is retried only with the same request UUID, message UUID, engine,
Provider and input. A null `message` means the recorded Agent is not yet ready;
query its state and repeat the same request. An existing message is returned
without replaying terminal input. Agent summaries include optional `presetID`.

After the original preset message or its linked automatic recovery retry succeeds
through native verification, use the original preset message ID for `apply-result`.
The Host checks the retry's backlink, role, conversation, directory and unchanged task text.
`apply-result` reads only the fixed regular `COLLECTION.json` (64 KiB maximum),
requires a nonempty regular `RESULT.md` (64 KiB maximum), and validates the
proposal against the persisted input. Source/kind/scope, original spellings and
confirmed alias mappings must match; missing or invented words are rejected.
The existing atomic vocabulary writer performs the merge. Caller-supplied paths,
ordinary Orbiters, unsuccessful messages and symlink results are rejected.
Creation IDs and message IDs are durable request identities. Create retains a
draft and does not send. Reusing a creation ID with changed arguments is rejected.
Restore never replays work; stop-waiting never kills an Agent. Workflow controls
preserve the existing revision, expiry, occupancy and native-verification rules.

Name the Room and tab title in the reply. Navigation markers are available for
associated Agents (`[CtrlX Agent: HOST_UUID/PANE_UUID]`) and Workflows
(`[CtrlX Workflow: WORKFLOW_UUID]`). Targets are revalidated when clicked.
Legacy `orbie tasks` commands remain removed. No Relay wire change is required.


## Room Notes (`notes`, alias `note`)

Notes are Host-backed records scoped to a persistent Room UUID. These methods
use the existing note archive and normal revision broadcasts; they do not paste
or send content to an Agent. New CLI commands check the socket Host's advertised
methods before sending an operation. They require the updated Mac Host, not a
new Relay protocol or iOS client.

| CLI | Socket method | Parameters / response |
|---|---|---|
| `notes rooms` | `notes.rooms` | Returns `rooms: [{id, name}]`, including resource-only Rooms. |
| `notes list` | `notes.list` | `room` or `pane_id`; optional `status`, `due` (boolean), `limit` (1–100, default 50), `offset`. Returns `revision`, previews, status, image counts, `reminder_date`, `is_due`, `total`, `next_offset`. |
| `notes show ID` (`get`) | `notes.get` | `id`, target. Returns `revision`, full `note.text` and ordered `note.content`. Plain CLI output prints text; `--json` includes content and image data. |
| `notes export ID --output FILE` | `notes.get` | Writes only ordered content JSON locally, suitable for `--content-file`. |
| `notes add` (`create`) | `notes.create` | `id`, target and a content source. Same ID and content may be retried. |
| `notes update ID --revision UUID` | `notes.update` | `id`, target, current archive `revision` and replacement content. |
| `notes status ID active\|pending\|done --revision UUID` | `notes.setStatus` | `id`, target, `revision`, canonical `status`: `active`, `pendingAcceptance`, `done`. |
| `notes reminder ID YYYY-MM-DD\|clear --revision UUID` | `notes.setReminderDate` | `id`, target, `revision`, `date`: date-only YYYY-MM-DD string or null. Preserves content/status. |
| `notes delete ID --revision UUID` | `notes.delete` | `id`, target, `revision`. Deletes only that note. |

Targets use `--room NAME_OR_UUID` or `--pane`; the calling `$TMUX_PANE` is used
only when no Room or explicit pane was supplied. There is no active-room fallback
outside a terminal. Room identity is pinned before file I/O and rechecked before
saving; a closed Room cannot be recreated by a delayed write. Prefer the UUID
returned by `notes rooms` to a mutable display name.

Content options are `--text`, `--text-file`, `--image` (repeatable), or
`--content-file`. Text may accompany images; content JSON is exclusive with other
sources. CLI file paths are expanded to absolute paths and read on the socket
Host. Only regular files are accepted. Inline text is capped at 64 KiB; UTF-8 text
and content JSON files at 16 MiB; PNG/JPEG images at 8 MiB each; complete encoded
note content at 16 MiB. Export preserves text/image ordering. Text-only edits of
image notes fail rather than losing pictures; use export and `--content-file`.

Lists use a 512 KiB receive budget and omit image bodies; one full-note response
has a 48 MiB receive budget. All requests have a 30-second command deadline.
Writes acknowledge `room_id`, note `id` and the new `revision`, not the note body.
Updates/deletion/status changes reject stale revisions; refresh before retrying.
No note contents or clipboard data are logged.

```sh
ctrlx notes rooms --json
ctrlx notes list --room ROOM_UUID --status pending --json
ctrlx notes add --room ROOM_UUID --id NOTE_UUID --text 'Check the result' --json
ctrlx notes add --room ROOM_UUID --image /absolute/screenshot.png --json
ctrlx notes show NOTE_UUID --room ROOM_UUID
ctrlx notes export NOTE_UUID --room ROOM_UUID --output note.json
ctrlx notes update NOTE_UUID --room ROOM_UUID --revision REVISION_UUID --content-file /absolute/note.json --json
```

## Host cache and Relay diagnostics

`ctrlx cache info --json` (`cache.info`) returns `files` (path, existence, disk,
reclaimable and maximum bytes) and `network` (disk/memory usage and capacities).
`ctrlx cache clean --kind files|network|all --json` (`cache.clean`, parameter
`kind`, default `files`) returns remaining information for the selected cache.
File cleanup reuses Settings' expiry/active-lease policy; it does not delete source
files or build caches. Network cleanup removes cached responses. Neither command
accepts Room/window/pane targeting; the app owning `--socket` is the target.

`ctrlx relay speed-test [--server URL] --json` (`relay.speedTest`) defaults to
Settings' Relay URL and existing server-scoped credentials. It exposes no tokens.
The measurement transfers up to 8 MiB counted toward metered quota, is bounded to
90 seconds and has a 110-second CLI deadline. Concurrent CLI tests are rejected.
Results: `connection_ms`, average `latency_ms`, `latency_samples_ms`, `jitter_ms`,
`upload_mbps`, `download_mbps`, `measured_at`. Self-hosted transport behavior and
TLS credential checks are inherited from the existing Settings implementation.

## Workflow start overrides

Orbie can read pending approvals in `workflows run`. Only a human using the
Host or a paired Viewer can authorize the exact proposal. Continue and renewal
cannot approve it. Query the original run after a lost reply. A failed protected
action requires checking the actual outcome before planning a new run.

Verified Orbie may extend `orbie workflows start` with `--task TEXT` or
`--task-file FILE`, `--bindings FILE`, and `--launch-specs FILE`. Initial task
text is bounded to 128 KiB; bindings and launch-spec JSON to 64 KiB each. These
add `initialInput`, `roleBindings`, and `roleLaunchSpecs` to
`orbie.workflows.start`; all existing revision, request-ID, expiry and peer checks
remain. Overrides affect the run snapshot only. A changed override with a reused
request ID is rejected. A role cannot appear in both `roleBindings` and
`roleLaunchSpecs`. Initial text overrides have no attachments; otherwise
the saved initial input is retained. Stored attachment IDs remain managed by
existing Workflow validation.

Roles may alternatively be preconfigured for on-demand runtime creation via
`agentLaunchSpecs` on `AgentWorkflowDefinition` (saved via `workflow save` /
`orbie workflows save`) or per-run `--launch-specs` overrides on `workflow start`
/ `orbie workflows start`. Each `AgentWorkflowAgentLaunchSpec` specifies
`pluginID`, optional `providerID`, optional `modelSelection` (`model` and
`effort`), `destination` (`followBoundRole`, `existingRoom`, or `newRoom`), and
optional `session`, `workingDirectory`, and `roomName`. Start performs static
preflight validation (plugin/CLI readiness, model/effort, destination
resolvability, and attachment capabilities); actual Agent tabs are created
lazily on first step reach with durable creation IDs and remain open after the
run ends. Step prompts also include the bound Agent's working directory right
above the invocation footer so Agents stay anchored to their workspace.

For a verified local source, including one still working, use
`ctrlx orbie agents fork ID --conversation-id NATIVE --runtime-id RUNTIME --directory /project --title Fix --request-id UUID`.
The Host rechecks the source without sending input or moving it. The copy
shares the project files. Reconcile a lost response with the same creation
UUID and arguments. An unresolved `creation/UUID` requires inspection.

Bindings are keyed by role UUID. Pass the complete entry from `agents discover`
for every active role to check the process, conversation and directory again
on start. The original format using just `hostID`, `windowID` and `paneID`
UUIDs remains available for durable targets. Use one format per request.
The Host verifies known roles and same-Host targets, then reuses ordinary
Workflow launch/occupancy/native verification. Other control methods reject these
start-only parameters. Step ordering, per-step initial-task switches and loop
configuration remain supported through `workflows show`, `validate` and `save`
with the complete definition JSON; they do not require duplicate CLI toggles.

## CLI/App diagnostics and Agent-side plugin maintenance

`ctrlx --version` and `ctrlx version --json` work without a running App. Packaged
CLI versions come from their enclosing App's Info.plist; SwiftPM products report
`development`. Version JSON returns executable and resolved socket paths.
`ctrlx doctor [--agent PLUGIN_ID] [--config-root PATH] --json` reads
`system.diagnostics` (no params), returning App version/build/path, API version
and methods, and combines it with the CLI's identity. It never repairs state.
New local methods are gated by `system.capabilities`. RPC, unsupported-method
and socket/transport failures honor `--json` and return nonzero; usage/argument
validation errors remain ArgumentParser stderr diagnostics.

`agent-plugin status|install|update|reinstall|uninstall PLUGIN_ID` is separate
from URL-installed sidecar `plugin update`. RPC methods are
`agentPlugin.status/install/reinstall/uninstall`; params are `plugin_id` and
optional absolute `config_root`. Supported built-ins: codex, traex, claude-code,
antigravity. These share Settings' per-configuration lock and never enable a
disabled core. Status reports resolved root, status, installed/bundled versions,
component versions, update availability and explicit check errors. Install/update
fills missing or older components; reinstall refreshes same-version skills while
preserving newer versions and unchanged independent hooks. Claude and Traex use
native skills-only uninstall/install where their update/install retains old
same-version payloads; a failure is explicit and may require a retry. No direct
cache editing or Agent executable upgrade occurs. Antigravity's native package
contains both shared skills and its unchanged bridge; its package version advances
with shared-skill releases. Native CLI sessions may need reload/restart at a safe
boundary before using updated skills.

Run `python3 scripts/check-agent-skill-versions.py` before committing shared skill
changes (default base HEAD), or pass `--base REF` for a committed range. It requires
skill package bumps for Claude/Codex/Traex and agy's monolithic native package,
without requiring independent hooks bumps. `scripts/sync-codex-skills.sh` remains
the single source-to-App mirror step; packaged skills are not edited separately.

## Paired Host/workspace diagnostics

`hosts list` (`host.list`, no params) returns local plus paired Hosts, exact pair
IDs and connection/snapshot state. `hosts workspace [local|PAIR_ID] [--room NAME_OR_UUID]`
uses `host.workspace` with `host`, optional `room`. It reads retained App models;
it does not reconnect, retry recovery, run shell commands, or send terminal input.
Remote results contain snapshot time, stale/connected/authoritative flags, terminal
panes with stable workspace IDs, resource tabs and per-pane recovery messages.
Local results additionally expose recovery phase/error/failures and known stopped
panes from the recovery model. Null dead state is unknown, not alive. Offline or
non-authoritative snapshots cannot confirm deletion. Pair ID scopes every tmux
runtime ID; it does not make unrelated CLI methods target that remote Host.
Browser URLs, control grants, auth keys and native transcript paths are excluded.

## Authenticated current-Agent inspection and Fork/Handoff

Ordinary Agents may call `agent current` (`agent.current`, no params),
`agent receipt MESSAGE_UUID` (`agent.receipt`, `message_id`), and
`workflow status --invocation UUID` (`workflow.status`, `invocationId`). All use
kernel-authenticated peer ancestry and current native conversation checks; target
overrides do not grant authority. Receipts belong to this Agent's conversation,
with native acceptance/status, retry correlation and a bounded answer preview.
Workflow status includes only this invocation's node/round/status, native
acceptance, completion/finish/loop-exit requests, recovery attempt flag, and
background-wait state (`backgroundReplyReceived`, `backgroundTurnId`,
`waitingForBackgroundWork`, `statusHint`).
Neither surface grants Orbie management or changes Workflow state.

`agent fork prepare` (`agent.fork.prepare`, no params) returns `preparation` using
the same verified source, Provider/worktree inspection and context preview as the
Mac/iOS panel. `agent fork start` uses `agent.fork`; required params are
`request_id` (stable UUID) and `conversation_id` (source sessionID from prepare).
Optional params: `name`, `target_agent`, `context`, `provider`,
`inherit_configuration`, `default_configuration`, `model_policy` (`inherit_source` | `target_default` | `custom`),
`model`, `effort`, `directory`, `worktree`, `expected_head`,
`allow_uncommitted`, `prompt`, `pinned_items`, `return_to`. Worktree requires its
prepared HEAD and excludes directory; dirty files require explicit confirmation.
Context forks use portable history for the same Agent; another target Agent uses
handoff. Native forks (including cross-subscription Codex and Claude Code forks)
inherit verified live or startup model/effort by default unless
`--default-configuration` (`model_policy: target_default`) or `--model`/`--effort`
are supplied; specifying only `--effort` inherits the verified source model and
overrides its reasoning effort. Return requires the prepared target Agent and
handoff UUID, retaining that target's tab/configuration. All launch validation,
request-ID deduplication, native history and context delivery reuse
`AgentForkService`/`AgentHandoffService`. Retry an unchanged request ID after a
transport timeout; do not generate a new one. Source Agents keep running.
Experimental Agent Chat's full control API remains outside this CLI upgrade.

---

## Full-Capability CLI Surface & Four-Tier Authority Model

CtrlX enforces a four-tier local Unix-socket caller authority model (`CLICallerAuthorizer`)
derived from kernel peer process ancestry (`LOCAL_PEERPID` / `proc_pidinfo`) rather
than client-supplied flags or environment variables:

- **Tier 0 (General Local / Read-Only)**: Local discovery, diagnostics, `list-*`,
  `agent inspect`, `agent model list`, `agent form list`, `workflow list/runs/approvals`,
  `orbiter list/show/history`, `files list/info/read/search`, `resources list`,
  `host.dashboard`, `pairing.status`, `license.status`, `feishu.status`, and read streams.
- **Tier 1 (Authenticated Self-Agent)**: Kernel ancestry matches a single live managed
  Agent instance (`agent current/receipt/fork`, `workflow status/attachments/complete-step/exit-loop/return-to-loop/finish`,
  `context read`, `browser`, `ios`, and self-pane `agent model set` / `agent.title.sync`).
- **Tier 2 (Authenticated Main Orbie)**: `orbie.*` commands verified against the enabled
  main Orbie process and active native conversation (including `orbie workflows invocations`,
  `orbie workflows text`, `orbie workflows background-result`, and `orbie workflows start --notify`).
- **Tier 3A (Local Non-Agent Operator)**: Kernel ancestry intersects neither any live
  managed Agent process nor any Agent pane shell PID (`operator_only` if called from inside
  an Agent tree, even with `$TMUX_PANE` unset; fail-closed if peer ancestry is unavailable;
  can be disabled globally in Settings via `operatorCLIEnabled`). Covers operator Workflow/Orbiter
  mutations, cross-pane Agent controls (`agent restart/recover/mark-handled/handoff retry`,
  `agent yolo off`), `rename-room`, `move-tab`, `reorder-windows`, `tab-layout`, `workbench`,
  `resize-pane`, `drop-files`, `files open/close/save-markdown/upload`, `resources open/send-path/revoke/return-control/close-room`,
  `hosts reconnect`, and ALL remote `--host <pairID>` write commands.
- **Tier 3B (Operator + Host Human Confirmation)**: Requires Tier 3A AND an interactive
  confirmation dialog on the Mac Host (cancels safely on decline or 120s timeout with
  `approval_cancelled` / `approval_timeout`, never downgrades): `workflow approve/reject`
  (`workflow.decide_approval`), `agent yolo on`, `agent trust-hooks`, `agent form respond`,
  `resources authorize`, `app update install`, `pairing code`, and `pairing unpair`.

### Agent Session Control Plane Commands

- `rename-window <window> <name> [--sync-agent] [--expected-conversation ID] [--expected-runtime ID]` (`window.set_name`) — Stage A tmux tab rename always succeeds independently; Stage B optionally syncs the active verified Agent title and returns structured `agent_sync`.
- `agent inspect [--pane %id]` (`agent.inspect`) — Returns full control target, native/effective conversation ID, non-secret `provider_id` and `account_alias`, workflow occupancy (`workflow`), model shortcuts (`model_shortcuts`), YOLO/permission mode, open form, handoff, and recovery status.
- `agent sync-title <window_id> <title> --conversation ID --runtime ID [--plugin ID]` (`agent.title.sync`) — Retries Agent session title synchronization only without touching the tmux window name.
- `agent model list|set|shortcuts` (`agent.model.list`, `agent.model.set`, `agent.model.shortcuts`) — Inspects/updates per-pane model & effort; `set` requires `--expected-conversation` to prevent cross-session miswrites; `shortcuts` accepts `show|hide [--model ID] [--effort LEVEL]` or `--hide-model/--hide-effort`.
- `agent yolo [status|on|off]` (`agent.yolo.get`, `agent.yolo.set`) — Inspects or toggles YOLO mode (`on` is Tier 3B).
- `agent trust-hooks` (`agent.hooks.trust`, Tier 3B), `agent mark-handled` (`agent.mark_handled`), `agent restart [--logout]` (`agent.restart`), `agent recover resume|shell` (`agent.recover`), `agent handoff retry [--handoff-id UUID]` (`agent.handoff.retry`).
- `agent form list` (`agent.form.list`) and `agent form respond --request-id ID [--allow|--deny|--approve|--reject|--decision VAL] [--choice VAL] [--text STR]` (`agent.form.respond`, Tier 3B; rejects stale `request_id`).

### Operator Workflows, Orbiters, Files, Resources & Host Operations

- **Operator Workflows (`workflow.*`)**: `workflow launch-catalog [--plugin-id ID] [--provider-id ID] [--refresh]`, `workflow list [--query Q] [--tag TAG] [--limit N] [--offset N]` (includes read-only built-in preset configurations), `workflow show`, `workflow runs [workflow_id] [--room-id UUID] [--limit N]`, `workflow run`, `workflow invocations`, `workflow text`, `workflow approvals [run_id]` (with target Agent, action node, verification status, and proposal excerpt), `workflow background-result`, `workflow validate|save [--clear-working-directory]|delete`, `workflow start ... --room-id UUID [--bindings FILE] [--launch-specs FILE] [--attachment UUID...] [--commit|--publish [--no-artifacts]] [--max-rounds N] [--notify]`, `workflow pause|resume|renew|remind|end|delete-run|accept-background [--turn-id ID] [--confirm-live-process] [--confirm-later-conversation] [--confirm-unrequested-completion]`, `workflow approve|reject <run_id> --approval-id <uuid> [--revision N] [--note TEXT]`, `workflow attachment upload|discard`.
- **Persistent Schedules (`schedule.*`, alias `timer`, and `orbie.schedules.*`)**: `schedule|timer list|show <id>|history <id>|create-message --name NAME [--agent AGENT_ID] --text TEXT (--at|--in|--every|--daily|--weekly|--cron) [--busy-policy skip|defer --max-delay-minutes M] [--notify-on-completion] [--no-notify-on-failure] [--disabled]|create-workflow --name NAME --workflow DEF_UUID --room-id ROOM_UUID [--input TEXT] [--commit|--acceptance|--publish [--no-artifacts]] [--max-rounds N] [--role-bindings-json '{"ROLE_UUID":{"hostID":"...","windowID":"...","paneID":"..."}}'] [--role-launch-specs-json '{"ROLE_UUID":{"pluginID":"...","destination":"newRoom","workingDirectory":"..."}}'] [--auth-duration-seconds S] (--at|--in|--every|--daily|--weekly|--cron)|update <id> --revision N ...|enable <id> --revision N [--reconfirm]|disable <id> --revision N|delete <id> --revision N|run-now <id> --revision N`. Tier 0 local reads; Tier 1 live Agents self-manage own plain-text message schedules only (max 20 incl. disabled, min 1m); Tier 2 Orbie uses `orbie schedules ...` (obeys `OrbieDirectoryGuard`, read-only during automatic reviews across both `orbie schedules` and `schedule`); Tier 3A local non-Agent operators manage all Host schedules and `--host <pairID>` remote writes (requires `agentScheduleVersion == 1`). Plain text only (`<= 32,000` UTF-8 bytes + tracking tag <= plugin limit; attachments rejected). Built-in presets require role assignments via `role_bindings` (`AgentWorkflowTarget` JSON objects) and/or `role_launch_specs` (`AgentWorkflowAgentLaunchSpec`).
- **Operator Orbiters (`orbiter.*`)**: `orbiter list|directory [--offset N]`, `orbiter show <id>` (prints reusable `bot/<uuid>` + `revision`), `orbiter settings [<id>]`, `orbiter history <id> [--limit N] [--ending-at UUID]`, `orbiter draft <id> [--message-id UUID]`, `orbiter prepare <id> --revision N`, `orbiter save --file <json>`, `orbiter enable|disable|delete <id> --revision N`, `orbiter run-now <id> --revision N [--message-id UUID]`, `orbiter clear-baseline <id> --revision N --expected-baseline UUID`, `orbiter send <id> (--text STR | <text>) [--message-id UUID]`, `orbiter restore|open <id>`, `orbiter dismiss-suggestion <id> --message-id UUID`, and `orbiter main status|enable|disable|create|reset|clear-unstarted`.
- **Host Files & Resource Tabs (`files.*`, `resources.*`)**: `files tabs|open [path]|close|list|info|repo-info <rel-path> [--project-dir DIR | --pane %id]|read|download|save-markdown|upload <file> --to <dir-or-path> [--idle-timeout S]|search (<query> --path <dir> | <dir> <query>)`; `resources list|agents --room UUID|open <files|browser|simulator> --room UUID [--location LOC]|send-path --room UUID --tab UUID --path PATH --agent ID|authorize|revoke|return-control --room UUID --kind KIND --tab UUID [--agent ID]|close-room --room UUID`.
- **Room / Window / Pane / Input / Notes Extensions**: `set-pinned on|off`, `rename-room`, `set-env`, `tab-layout [move|move-to-end|group|ungroup|move-group|--file JSON]`, `workbench [set-split --room NAME --left ID --right ID [--ratio 0.5] | clear --room NAME]`, `new-room --plugin/--provider/--worktree/--expected-head/--allow-uncommitted/--emoji/--pinned/--require-agent`, `new-window --plugin/--provider/--resource-session`, `move-tab`, `reorder-windows`, `split-pane --size-fraction`, `set-layout`, `resize-pane`, `pane-processes [--pane %id | --window ID]`, `start-project --room/--provider/--worktree/--expected-head/--allow-uncommitted/--name`, `paste [--text STR | <text> | --file PATH | --stdin]`, `send-raw --hex`, `drop-files`, `notes patch <id> --revision UUID --file <patch_json>`, `notes thumbnail <id> [--index N | --image-id <64-hex>] [--output FILE]`.
- **Host Ops & Completion**: `dashboard` (alias `usage`), `hosts reconnect <pair_id>`, `app update check|install`, `pairing status|code|unpair`, `license status`, `feishu status`, `completion zsh|bash|fish`.

### NDJSON Streaming & Event-Driven Wait

Streaming methods reuse the same Unix socket with newline-delimited JSON frames
(handshake with `"stream": true` and `"subscription_id"`, event frames `JSONRPCStreamEvent`,
and terminal `stream.end` with `reason`, bounded at 256 frames / 4 MiB with `stream_lagged`
backpressure protection — never silently dropping terminal bytes):

- `ctrlx events [--topic agent,workflow,rooms,notes] [--pane %id] [--room NAME] [--timeout S] [--json]` (`events.subscribe`)
- `ctrlx wait agent --until idle|working|waiting|done|ended|form [--pane %id] [--timeout S] [--json]` (exits `124` on timeout; exits `0` immediately when initial snapshot already matches)
- `ctrlx wait workflow <run_id> --until completed|paused|ended|approval_required|approval|failed|terminal [--timeout S] [--json]` (exits `124` on timeout; exits `0` immediately when initial snapshot already matches)
- `ctrlx stream [--pane %id] [--raw] [--encoding base64|utf8] [--no-snapshot] [--json]` (`terminal.stream`, reusing `PaneStreamManager` ordered control-mode snapshot + live bytes)
- `ctrlx plugin logs <id> -f [--json]` (`plugin.logs.stream`, rotation-safe live tailing with legacy polling fallback emitting NDJSON frames in `--json` mode on older Hosts)
- `ctrlx files upload <local_file> --to <target> [--idle-timeout S]` (`files.upload.stream`, progress-framed chunked upload with per-chunk idle timeout and disconnect cancellation; falls back to unary `files.upload` on older Hosts)
- `ctrlx build run [--cwd DIR] [--workspace-key KEY] [--label TEXT] [--compiler-jobs N] [--no-inject-jobs] [--timeout S] [--fallback-if-unavailable] -- <command...>` (`build.acquire` + `build.release`: pure in-memory Host concurrency slot lease; executes `<command...>` locally in the caller's own process tree with native stdio/TTY/env, sending only safe tool/label metadata to Host; injects `-j`/`-jobs` for direct `swift build`/`swift test`/`swiftc`/`xcodebuild` unless overridden and exports `CTRLX_BUILD_JOBS`; cancels wait or terminates local child before releasing the slot on `--timeout` exit `124`, Ctrl-C exit `130`, `SIGTERM` exit `143`, or Host `build.cancel_requested` exit `130`; rejects `--json` and `--host`)
- `ctrlx build status|list|cancel|config|clear-completed` (`build.status`, `build.list`, `build.cancel`, `build.config.get`, `build.config.set`, `build.clear_completed`; `config` writes and `clear-completed` require Tier 3A operator authority; `build.release` is strictly restricted to the exact lease-holding CLI process with `lease_holder_only`)

### Cross-Host Remote Execution (`--host <pairID>`)

Passing `--host <pairID>` (before or after the subcommand) forwards supported workspace,
Agent, notes, files, resources, workflow, schedule, orbiter, and dashboard commands through the
local Mac App's authenticated E2EE `ViewerConnection` (`CLIRemoteHostBridge`):

- Remote `system.capabilities` is computed dynamically from `CLIRemoteHostBridge.RemoteMethod`
  filtered by the target Host's negotiated `SessionStateMessage` flags; unimplemented
  methods are never advertised.
- Offline paired Hosts return `host_offline` immediately (never auto-reconnects;
  use `ctrlx hosts reconnect <pairID>` explicitly).
- Missing capabilities on older remote Hosts fail with `unsupported_on_remote_host`.
- Local `$TMUX_PANE` inference is suppressed and remote path arguments are passed
  verbatim without local `~` or CWD expansion.
- Strictly local commands (`ping`, `wait-ready`, `identify`,
  `current-room`, `set-env`, `set-layout`, `set-progress`, `doctor`, `cache`, `relay`,
  `plugin`, `agent-plugin`, `agent current/receipt/fork/run`, `account`, `vault`, `build`, `context`, `apply`, `edit`,
  `notify`, `find-emoji`, `hosts list/workspace/reconnect`, `app update`, `pairing`,
  `license`, `feishu`, `events`, `wait`, `stream`, `orbie`, Tier 1 `workflow status/attachments/complete-step/exit-loop/return-to-loop/finish`)
  reject `--host` client-side before opening a socket connection.

### Local Offline Account & Vault Commands (`account`, `vault`, `agent run`)

These commands operate directly on the local Mac without requiring the CtrlX GUI Host
socket and always reject `--host <pairID>`. All `--json` outputs and errors follow the
standard `{"id","ok",...}` envelope (`--` separates passthrough args for `agent run`):

- `ctrlx account add <codex|claude-code|antigravity> <alias> [--no-unified-login]` — Allocates an isolated directory (`~/.ctrlx/a/cN`, `kN`, or `gN`), verifies binary isolation for Antigravity, runs native CLI login with scrubbed API environment variables (`--no-unified-login` uses `AGY_UNIFIED_LOGIN=0` for free personal or unlicensed Workspace accounts; on interactive TTY without `--json`, failed Antigravity unified login cleans up the failed directory first and offers a single `[y/N]` prompt to retry with `--no-unified-login`), detects duplicate official accounts, and registers the alias in `~/.ctrlx/vault/accounts.json` (`0600`).
- `ctrlx account ls [--plugin <codex|claude-code|antigravity>] [--refresh] [--json]` — Lists default and managed subscription accounts with unified Provider IDs (`openai:c1`, `anthropic:k1`, `google:g1`) and active directory resolution.
- `ctrlx account use <codex|claude-code|antigravity> <alias|id|provider_id|default> [--here]` — Sets the global default subscription account or binds it to the current working directory.
- `ctrlx account rm <codex|claude-code|antigravity> <alias|id|provider_id> [--purge-dir]` — Removes an account entry while preserving files on disk; `--purge-dir` requires an interactive TTY confirmation matching the alias.
- `ctrlx vault status [--json]` — Reports `CtrlXVault.app` Data Protection Keychain capability (or graceful degradation on unsigned/community builds without a provisioning profile).
- `ctrlx vault set --plugin <codex|claude-code|antigravity> --provider <id> --url <https://...> --auth <bearer|api-key|auth-token|x-goog-api-key>` — Stores an origin-bound API key in `CtrlXVault.app` via Touch ID (secret read from TTY/stdin, never argv; never provides `get`/`export`).
- `ctrlx vault ls [--plugin <codex|claude-code|antigravity>] [--json]` — Lists non-secret Vault provider bindings from `~/.ctrlx/vault/providers.json`.
- `ctrlx vault rm --plugin <codex|claude-code|antigravity> --provider <id>` — Deletes a Vault key after Touch ID verification.
- `ctrlx vault migrate [--plugin <codex|claude-code|antigravity>] [--delete-legacy]` — Interactively migrates legacy `login.keychain-db` custom Provider keys (including Antigravity's legacy single `gemini` key) into `CtrlXVault`.
- `ctrlx agent run <codex|claude-code|antigravity> [-a <alias>] [--provider <id>] [-- <extra-args...>]` — Launches Codex, Claude Code, or Antigravity locally with the selected subscription account (`google:gN`, `adc`, etc.) or Tier-3 `CtrlXVault` loopback placeholder proxy, preserving `native_chat.py` inside CtrlX panes.
