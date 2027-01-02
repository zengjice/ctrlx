# Persistent Schedules (Timers)

`ctrlx schedule` (alias `ctrlx timer`) manages Host-owned persistent schedules
that send a tracked plain-text message to an Agent or start a Workflow. All
schedules run on the Host Mac (never on the Relay or iOS) and are independent
of Orbiter Bots.

## Command summary

```bash
ctrlx schedule list [--host PAIR_ID] [--json]
ctrlx schedule show SCHEDULE_UUID [--host PAIR_ID] [--json]
ctrlx schedule history SCHEDULE_UUID [--host PAIR_ID] [--json]
ctrlx schedule create-message --name "Check logs" --agent AGENT_ID --text "Summarize errors" --every 15m [--json]
ctrlx schedule create-workflow --name "Nightly feature check" --workflow DEF_UUID --room-id ROOM_UUID --input "Run checks" --role-bindings-json '{"ROLE_UUID":{"hostID":"HOST_UUID","windowID":"WIN_UUID","paneID":"PANE_UUID"}}' --daily 09:30 [--json]
ctrlx schedule update SCHEDULE_UUID --revision N [--name ...] [--text ...] [--cron "..."] [--busy-policy skip|defer --max-delay-minutes M] [--json]
ctrlx schedule enable SCHEDULE_UUID --revision N [--reconfirm] [--json]
ctrlx schedule disable SCHEDULE_UUID --revision N [--json]
ctrlx schedule delete SCHEDULE_UUID --revision N [--json]
ctrlx schedule run-now SCHEDULE_UUID --revision N [--json]
```

Built-in presets (and custom workflows with unbound roles) require every active
role to be assigned via `--role-bindings-json` (mapping role UUID to an
`AgentWorkflowTarget` object `{"hostID":"...","windowID":"...","paneID":"..."}`,
not a bare Agent ID string) and/or `--role-launch-specs-json` (mapping role UUID
to an `AgentWorkflowAgentLaunchSpec` auto-create object such as
`{"pluginID":"codex","workingDirectory":"/path/to/repo","destination":"newRoom"}`).
Inspect preset role UUIDs with `ctrlx workflow show DEF_UUID [--acceptance] --json`.

`ctrlx timer ...` accepts identical subcommands and flags. From a verified
Orbie conversation, use `ctrlx orbie schedules <subcommand>` (local Host only).

## Trigger syntax (Host current time zone)

Supply **exactly one** trigger flag when creating a schedule:

- `--at ISO8601`: one-shot at an explicit timestamp (e.g. `2027-01-04T09:05:00+08:00`). Must be in the future when enabled.
- `--in DURATION`: one-shot relative delay (`30s`, `5m`, `2h`, `1d`).
- `--every INTERVAL`: repeating fixed interval anchored to creation time (`1m`, `15m`, `2h`, `1d`; **minimum 1m**, seconds rejected).
- `--daily HH:MM`: 24-hour Host wall-clock time (`00:00`–`23:59`).
- `--weekly DAYS@HH:MM`: comma-separated weekdays (`sun`..`sat` or `0`..`7`, where `0` and `7` are Sunday), e.g. `mon,fri@09:30`.
- `--cron "MIN HOUR DOM MON DOW"`: strict numeric 5-field cron supporting `*`, comma lists (`1,3`), ranges (`9-10`), and positive steps (`*/15`).
  - When both DOM and DOW are restricted (not `*`), either match triggers (OR semantics).
  - DST missing wall-clock times are skipped; DST repeated times fire only on the first occurrence.
  - Impossible calendar dates (e.g. `0 9 31 2 *`) are rejected on save.

## Busy, missed-fire, overlap and drift rules

- **Plain text only**: scheduled messages and Workflow `initial_input` allow plain UTF-8 text up to **32,000 bytes** (no terminal control characters except `\n`/`\t`). The formatted message including `[CtrlX message: <UUID>]` must also fit the target plugin's `maximumInputBytes`. Attachments (including attachments inside expanded custom Workflow definitions) are rejected.
- **Busy policy**: default `--busy-policy skip` records `skipped` and notifies when the target Agent is busy, has an unsent terminal or Host-visible local chat draft, is occupied by a Workflow or unfinished message, or is offline/exited (CtrlX never forces terminal input or cold-starts exited Agents). Optional `--busy-policy defer --max-delay-minutes M` (1–1440) retries within `M` minutes from first claim, delivers at most once, never stacks backlog across cycles, and cancels on `disable`/`delete`.
- **Missed fires**: recurring schedules catch up **at most once** after Mac sleep or restart and advance `nextRunAt` strictly past `now`. One-shot schedules catch up once if late by **≤ 24 hours** (`24:00:00` inclusive) and mark `missed` (auto-disabled) beyond 24 hours.
- **Workflow overlap**: each Workflow schedule allows **at most one** non-terminal Run (`running`, awaiting approval, `paused`, `finishing`) tracked by `activeRunID`. Subsequent triggers follow the busy policy.
- **Target or revision drift**: if a Workflow configuration revision changes, or a bound Agent changes plugin, native conversation, or working directory, the schedule automatically pauses (`needsReconfirmation: true`). Same-conversation + same-directory process restarts continue automatically. After reviewing the target, re-enable with `--reconfirm`:

```bash
ctrlx schedule enable SCHEDULE_UUID --revision N --reconfirm --json
```

- **Run Now**: rejected for disabled or paused schedules; executes once with `triggerKind: "manual"`, does not modify `nextRunAt`, and does not consume one-shot schedules.

## Layered authority model

Caller identity is always verified from kernel Unix socket peer ancestry (`PluginIngressPeer`). Supplying spoofed owner, pane, session, conversation, process, or host parameters is rejected.

| Caller tier | Allowed operations | Limits |
|---|---|---|
| **Tier 0 (any local process)** | `schedule list\|show\|history` | Read-only |
| **Tier 1 (ordinary live coding Agent)** | `schedule create-message\|update\|enable\|disable\|delete\|run-now` on **own** self-created message schedules | Self target only (`--agent` optional); max **20** self schedules per durable `AgentID` (including disabled); min repeat **1m**; cannot start Workflows, message other Agents, mutate Operator/Orbie schedules, escalate via `update`, or manage schedules from a prior conversation |
| **Tier 2 (verified main Orbie)** | `ctrlx orbie schedules ...` on this Host | Enforces `OrbieDirectoryGuard` for auto-create Workflow folders; **read-only during automatic Orbie reviews** (blocks writes on both `orbie schedules` and general `schedule`) |
| **Tier 3A (non-Agent local operator)** | All local `schedule` commands and remote `--host PAIR_ID` writes | Requires `operatorCLIEnabled`; remote `--host` requires paired Host with `agentScheduleVersion == 1` |

## History, success semantics and `uncertain` results

Inspect recent executions (up to 20 retained per schedule) with:

```bash
ctrlx schedule history SCHEDULE_UUID --json
```

- **Success**: a scheduled message settles as `succeeded` only after CtrlX verifies a native acceptance receipt from the pinned Agent session (not merely when input is written; later task failure does not flip schedule success). A Workflow schedule settles as `succeeded` when `AgentWorkflowService` creates the Run (`requestID == fireID`).
- **Handling `uncertain` outcomes**: if a Host restarts or acceptance times out after dispatch started, CtrlX records `uncertain` and **never auto-resends**. Do **not** blindly run `run-now` or recreate the schedule; first inspect the target Agent terminal/history (`ctrlx capture-pane`, `ctrlx agent inspect`) or Workflow runs (`ctrlx workflow runs`) to confirm whether the action already took effect.

## Troubleshooting

- `revision_conflict`: another update or automatic fire incremented `revision`. Re-read with `ctrlx schedule show SCHEDULE_UUID --json` and retry with the latest `--revision`.
- `needs_reconfirmation`: inspect `pausedReason` in `schedule show`, verify the target Agent or Workflow revision, then run `schedule enable --reconfirm` or `schedule update`.
- `quota_exceeded`: self-managed Agents are capped at 20 schedules (including disabled). Delete obsolete schedules before creating new ones.
- `operator_only` / `permission_denied`: Agents cannot mutate other Agents' or Operators' schedules, start Workflows via `schedule`, or write remotely via `--host`.
- `unsupported_on_remote_host`: the paired remote Host Mac is running an older CtrlX version without `agentScheduleVersion`.
