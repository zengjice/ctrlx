---
name: ctrlx-cli
description: Manage CtrlX rooms, windows, panes, notes, caches, Relay diagnostics and plugins with the CLI; send input/notifications, or manage Agents, Orbiters and Workflow runs as Orbie.
---

# CtrlX CLI

`ctrlx` controls the local CtrlX Mac app over a Unix socket. Prefer it to raw
tmux for operations it exposes. Use `ctrlx <command> --help` for flags supported
by the installed version; read only the reference needed for the task below.

## Connect and resolve the target

```bash
ctrlx ping
ctrlx identify --json
ctrlx list-rooms --json
ctrlx list-windows --room work --json
ctrlx list-panes --window work:0 --json
```

- The older CLI names (such as `list-sessions` and `--session`) still work.
- Use IDs returned by these commands, not example IDs: room targets are tmux session names,
  windows are `session:index`, panes are `%N`.
- Most contextual commands infer the calling pane from `$TMUX_PANE`. Outside
  tmux, defaults may fall back to the active UI target; specify the target.
  `current-room` returns the first attached room, **not** necessarily the
  caller's or the UI selection; use `identify` for caller context.
- Target flags are command-specific even though help lists shared options:
  `send` uses `--pane`; window creation uses `--room`; pane listing uses
  `--window`; room labels use `--room` (not `--pane`/`--window`).
- Socket priority: `--socket` → `$CTRLX_SOCKET` → `$TMPDIR/ctrlx.sock`.
  This is **not** the tmux socket; do not pass it to `tmux -S`.

Missing `ctrlx` on PATH does not mean the CLI is unavailable. Before reporting it
missing or asking to install it, check the bundled executable:

```sh
"/Applications/CtrlX.app/Contents/MacOS/CtrlXCLI" --help
"/Applications/CtrlX.app/Contents/MacOS/CtrlXCLI" browser --help
```

Use that quoted absolute path in place of `ctrlx` in every command when needed.
`browser` and `ios` are subcommands of the same executable; they do not require
separate `ctrlx-browser`, `agent-browser` or simulator CLI installations. If the
app is installed elsewhere, use its `Contents/MacOS/CtrlXCLI`. The installed App
automatically configures the current user's `~/.local/bin/ctrlx`; open a new
terminal after its first launch. **CtrlX → Install Command Line Tool…** or
**Reinstall Command Line Tool…** retries setup if needed. A socket connection
failure means check the app/socket; use `wait-ready --timeout 30` during startup.
On `not_found`, re-list once and resolve a fresh target; do not retry stale IDs.

## Orbie management
As Orbie, answer questions directly and [delegate every task](references/orbie.md).
Reuse project Agents in place or use Orbiters. For Workflows, [choose Agents per run](references/workflow-scenarios.md#choose-agents-for-each-run).
Use tracked commands for tasks and results. Raw `send --enter` provides no
receipt or verified result. Never borrow Orbie's process, socket identity or
conversation to use these commands.

## Common operations

| Intent | Command (replace example targets) |
|---|---|
| Read visible output | `ctrlx capture-pane --pane %3` |
| Create a room/window | `ctrlx new-room --name work --path /path/to/project`; `ctrlx new-window --room work --name logs` |
| Split / focus | `ctrlx split-pane right --pane %3`; `ctrlx select-pane %5` |
| Switch room/window | `ctrlx select-room work`; `ctrlx select-window work:1` |
| Rename a window tab | `ctrlx rename-window work:1 logs` |
| Type / submit / key | `ctrlx send 'text' --pane %3`; add `--enter` to submit; `ctrlx send-key enter --pane %3` |
| Close a window/room | `ctrlx close-window work:1`; `ctrlx close-room work` |

Inspection does not authorize input or closing rooms. `send` is literal text
without Enter unless `--enter` is given; submitting may execute a shell command.
Closing a window/room terminates its processes. Verify scope before either.

Capture the visible screen first; use `--scrollback` only for needed history.
For scripting, most `--json` results are `{id, ok, result}`; check exit status and
`ok` before using `.result`. Capture JSON contains `.result.content`.
`find-emoji --json` instead returns a bare array; `edit` produces no JSON result.

## Task-specific references
- [Room labels, progress, notifications, prompt editor and projects](references/workflows.md).
- [Room notes, cache management and Relay speed tests](references/notes-and-maintenance.md).
- [Reusable layouts, idempotent creation and raw tmux fallback](references/layouts.md).
- [Installed plugin inspection, trust, updates and removal](references/plugins.md).
- [Version/Host diagnostics, Agent plugins, current Agent and Fork](references/diagnostics-and-agents.md).
- [Reading collaboration attachments and requesting completion](references/workflows.md#agent-collaboration).
- [Direct socket requests and response fields](references/api-reference.md).

Do not read all references for a simple command. For a new sidecar, use `create-agent-plugin` if available.
