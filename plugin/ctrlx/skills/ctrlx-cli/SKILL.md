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

- Older aliases (`list-sessions`, `--session`) still work; use live IDs (rooms = session names, windows = `session:index`, panes = `%N`).
- Contextual commands infer `$TMUX_PANE`; outside tmux pass explicit targets. Use `identify` for caller context (`current-room` is the first attached room).
- Target flags are command-specific: `send`/`paste`/`notify`/`identify`/`edit` use `--pane`; `new-window` uses `--room` or `--pane`; `list-panes` uses `--window`; room labels (`set-title`/`set-color`/`set-emoji`/`set-pinned`/`set-state`) take `--room` or `--pane` (not `--window`).
- `--host <pairID>` forwards supported commands via the Mac's E2EE Viewer link without expanding remote paths locally. Operator writes (Tier 3A/3B) require a non-Agent process (`operator_only` inside Agents).
- Socket: `--socket` → `$CTRLX_SOCKET` → `$TMPDIR/ctrlx.sock` (not `tmux -S`).

Missing `ctrlx` on PATH? Use the bundled binary (which includes `browser` and `ios`):

```sh
"/Applications/CtrlX.app/Contents/MacOS/CtrlXCLI" --help
"/Applications/CtrlX.app/Contents/MacOS/CtrlXCLI" browser --help
```

The installed App configures `~/.local/bin/ctrlx` on first launch (**CtrlX → Install/Reinstall Command Line Tool…** retries setup). Use `wait-ready --timeout 30` during startup. On `not_found`, re-list once; never retry stale IDs.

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
| Rename / sync Agent | `ctrlx rename-window work:1 logs [--sync-agent]`; `ctrlx agent inspect --pane %3 --json` |
| Type / submit / key | `ctrlx send 'text' --pane %3` (add `--enter`); `ctrlx paste` / `ctrlx send-key enter --pane %3` |
| Close a window/room | `ctrlx close-window work:1`; `ctrlx close-room work` |
| Accounts & API Vault | `ctrlx account ls --json`; `ctrlx vault status --json`; `ctrlx agent run codex -a work -- --model gpt-5.4` |
| Queued Swift builds | `ctrlx build run -- swift build`; `ctrlx build status\|list\|cancel\|config` |
| Live wait / files / remote | `ctrlx wait agent --until idle --pane %3`; `ctrlx files list /path --json`; `ctrlx --host PAIR_ID dashboard --json` |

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
- [Persistent Agent & Workflow schedules (timers)](references/schedules.md).
- [Direct socket requests and response fields](references/api-reference.md).

Do not read all references for a simple command. For a new sidecar, use `create-agent-plugin` if available.
