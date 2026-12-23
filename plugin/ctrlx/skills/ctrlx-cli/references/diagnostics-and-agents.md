# Diagnostics and current-Agent operations

Use these when diagnosing version drift, a paired Host workspace, or this
Agent's native Fork/Workflow state. New commands check `system.capabilities`;
an older App must be updated before it can serve them.

## CLI/App and Agent plugin versions

```sh
ctrlx --version
ctrlx version --json
ctrlx doctor --json
ctrlx doctor --agent codex --config-root /absolute/codex-home --json
ctrlx agent-plugin status codex --json
ctrlx agent-plugin update codex --config-root /absolute/codex-home --json
ctrlx agent-plugin reinstall codex --config-root /absolute/codex-home --json
```

`version` reads this executable's enclosing App build without connecting.
`doctor` reports executable/socket, connected App build/path and API methods;
`--agent` adds installed/bundled skill and hook versions plus the resolved
configuration folder. It does not install, reconnect or run a speed test.

`agent-plugin` manages bundled Agent-side skills/hooks for `codex`, `traex`,
`claude-code` and `antigravity`. `install`/`update` fills missing or older
components. `reinstall` also refreshes same-version skills; newer versions and
unchanged independently installed hooks are preserved. Claude and Traex may
briefly remove only the skills component before reinstalling it through their
native CLI. An error remains a failure; inspect status and explicitly retry.
`uninstall` removes those CtrlX components from the selected configuration.
These commands change the Agent configuration only when authorized. They do
not update the Agent executable. `plugin update` remains sidecar maintenance.

## Paired Host diagnostics

```sh
ctrlx hosts list --json
ctrlx hosts workspace local --room work --json
ctrlx hosts workspace PAIR_ID --room ark --json
```

Use the exact pair ID from `hosts list`, not the display name or a raw `%N` from
another Mac. `workspace` reads retained App models: Room UUIDs, terminal windows,
panes, resource tabs and recovery messages. Remote data includes snapshot time,
connection/freshness and authoritative-pane flags. `stale` or absent data cannot
establish that a Room/pane was deleted. `dead: null` means unknown, especially
on older remote Hosts. No terminal input, reconnect or recovery retry occurs.
The socket still belongs to the local Mac; remote diagnostics do not make
other commands or Host-local file paths target that remote Mac.

## Current Agent, receipts and Workflow

```sh
ctrlx agent current --json
ctrlx agent receipt MESSAGE_UUID --json
ctrlx workflow status --invocation INVOCATION_UUID --json
```

These inspect only the calling process's verified Agent/conversation or supplied
Workflow invocation. They reject pane/Room/window overrides. A known UUID grants
no authority. Receipt status and Workflow completion requests are Host facts;
a running/accepted receipt does not mean the work is complete. Ordinary Agents
cannot use these commands to acquire Orbie's management rights.

## Native Fork and context handoff

```sh
ctrlx agent fork prepare --json
ctrlx agent fork start --request-id NEW_REQUEST_UUID --conversation SOURCE_SESSION_UUID --name new-agent --json
ctrlx agent fork start --request-id NEW_REQUEST_UUID --conversation SOURCE_SESSION_UUID --name context-copy --context --json
ctrlx agent fork start --request-id NEW_REQUEST_UUID --conversation SOURCE_SESSION_UUID --target-agent claude-code --name reviewer --prompt 'Review the changes' --json
```

Inspect preparation's source, Provider IDs, worktree HEAD, handoff preview and
unavailable reasons before launching. Start requires that same native
conversation and a UUID generated once per operation. Reuse the UUID and
unchanged arguments after a transport timeout; a new UUID can create another
Agent. The source keeps running. Native Fork inherits live model/effort/Provider
unless `--default-configuration` or `--provider` is given. `--context` uses
portable history for the same Agent; `--target-agent` selects another type.

Use `--directory` for another existing Host directory, or `--worktree NAME
--expected-head HEAD` from preparation. `--allow-uncommitted` explicitly confirms
dirty/untracked files are not copied. `--pin ITEM_ID` is repeatable for handoff
preview items. `--return-to HANDOFF_UUID --target-agent PLUGIN_ID` continues a
prepared return target and keeps its existing tab/configuration. These reuse
Host-native verified Fork/Handoff; they do not type commands into terminals.

## Agent Session Control Plane & Operator Authority

```sh
ctrlx agent inspect --pane %3 --json
ctrlx agent model list --pane %3 --json
ctrlx agent model set gpt-5.4 --effort high --expected-conversation CONV_ID --pane %3 --json
ctrlx rename-window work:0 "Auth Refactor" --sync-agent --json
ctrlx agent sync-title work:0 "Auth Refactor" --conversation CONV_ID --runtime RUNTIME_ID --json
ctrlx agent form list --json
ctrlx hosts reconnect PAIR_ID --json
ctrlx dashboard --json
```

- `rename-window --sync-agent` always renames the tmux tab first and reports
  Agent conversation sync separately under `agent_sync`; use `agent sync-title`
  to retry syncing the Agent title without modifying the tmux window name.
- `agent model set` requires `--expected-conversation` so stale scripts cannot
  switch models after a `/new` or `/resume` session change.
- Operator-only write commands (cross-pane `agent restart/recover/mark-handled/handoff retry`,
  `agent yolo`, `agent trust-hooks`, `agent form respond`, operator `workflow`/`orbiter`
  mutations, `files upload/save-markdown`, `resources authorize`, `hosts reconnect`,
  and `--host <pairID>` writes) enforce kernel peer-ancestry authorization:
  managed Agent processes receive `operator_only`, and Tier 3B high-risk actions
  additionally require interactive confirmation on the Mac Host.
- `agent inspect` also exposes non-secret `provider_id` and `account_alias` when
  a pane runs under a managed subscription account (`openai:c1`, `anthropic:k1`)
  or custom API Provider.

## Local Accounts, API Vault & `agent run` (Offline)

```sh
ctrlx account ls --json
ctrlx account add codex work
ctrlx account use codex work --here
ctrlx vault status --json
ctrlx vault ls --json
ctrlx agent run codex -a work -- --no-daemon
ctrlx agent run claude-code --provider openrouter
```

- `account`, `vault`, and `agent run` are local offline commands (they reject `--host`).
- Managed official subscriptions use unified Provider IDs (`openai:c1`, `anthropic:k1`)
  that also work across `new-room --provider`, `new-window --provider`,
  `start-project --provider`, and remote `--host <pairID>` launches.
- `vault set` / `vault rm` / `vault migrate` and Vault-backed `agent run` require
  macOS Touch ID (`.userPresence`) through `CtrlXVault.app` and never expose plaintext
  API keys to Agent processes or CLI output. `account rm --purge-dir` requires an
  interactive TTY confirmation.
