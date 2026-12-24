# Codex plugin — behavior spec

Normative per-event behavior for `CodexPluginCore` (spec §16). Mirrors the Claude
Code core; only the agent-specific differences are called out here. See
`docs/plugins/claude-code.md` for the shared mapping rationale.

- **Module:** `Sources/CodexPluginCore/`
- **Manifest:** id `codex`, display `Codex`, short `Codex`,
  `process_names: ["codex"]`, color `#3B82F6`.

The [Traex distribution](traex.md) reuses compatible parts of this module with
its own plugin identity, configuration home and native maintenance commands.
Codex-only model/trust automation and account handling do not imply Traex support.

## Settings (`settings.json`, snake_case)
| Key | Type | Default |
|---|---|---|
| `command_path` | String | `codex` |
| `auto_run` | Bool | `true` |
| `log_level` | enum | `info` |
| `export_telemetry` | Bool | `true` |
| `providers` | array | `[]` (`storage_mode`: `vault_data_protection`, `direct_loopback`, or legacy) |
| `default_provider_id` | String? | `null` (persists a custom API Provider ID in `settings.json`; official subscription defaults `openai` / `openai:<shortID>` are persisted in `~/.ctrlx/vault/accounts.json` via `ctrlx account use codex <alias\|shortID\|default>` or Settings → Agents → Codex) |
| `model_shortcut_defaults` | object | `{}` (hidden shortcut IDs by Provider; empty key means current CLI configuration; `openai:<shortID>` inherits `openai`) |

## Multi-account subscriptions & Tier-3 API Vault

- **Managed official subscriptions (`openai:<shortID>`)**: Isolated under `~/.ctrlx/a/c<N>` (tracked in `~/.ctrlx/vault/accounts.json`, mode `0600`) with `SUN_LEN` path validation (`< 100` UTF-8 bytes including `/app-server-control/app-server-control.sock`). Single-launch selections accept `openai`, `openai:<shortID>`, or a custom Provider ID; persisted global subscription defaults are written to `~/.ctrlx/vault/accounts.json` via `ctrlx account use codex <alias|shortID|default>` (or Settings → Agents → Codex), which clears `default_provider_id` in `settings.json` (and `--here` binds a directory in `accounts.json` with highest automatic precedence). Official subscription launches scrub `OPENAI_API_KEY`, `OPENAI_BASE_URL`, and `CODEX_API_KEY` (and `CODEX_HOME` for default `openai`), never proxy official OAuth tokens, and support `Logout and Resume` and `Exit and Resume` readiness checks. Account aliases flow to `DashboardAccount.configurationLabel`; quota reads retry `workspaceRouting` once with a 30s timeout and preserve `rateLimitResetCredits` when returned.
- **Tier-3 `CtrlXVault` custom API providers**: HTTPS providers stored in `CtrlXVault.app` (`storage_mode: "vault_data_protection"`) launch with outer `CtrlXVault proxy` → inner `native_chat.py` → `codex`, substituting `-c model_providers.<id>.base_url="__CTRLX_VAULT_BASE_URL__"` to the ephemeral `127.0.0.1:<port>` loopback proxy. New API sessions use a clean `~/.ctrlx/a/c-api` `CODEX_HOME`, while Fork and Resume preserve the source rollout `CODEX_HOME`. Plaintext API keys never enter `LaunchCommand.env`, tmux environment, recovery snapshots, or `config.toml`. Traex remains isolated from Codex managed accounts and `CtrlXVault`.

## Native automatic approval

The Codex hook bridge forwards `PermissionRequest` with a per-hook UUID.
The Host authenticates kernel ancestry, the current Agent process, workspace
pane and conversation before checking the pane's Host-local Yolo flag. ACK 2
instructs the bridge to print Codex's native
`hookSpecificOutput.decision.behavior = "allow"`. ACK 3 falls through to
native policy. ACK 1 only acknowledges receipt.

The decision can run while another pane or the preceding `PreToolUse` is
still publishing. Other pending Codex events in the same pane retain priority
so a conversation change takes effect first. State and notifications keep
their original FIFO position and recheck ownership before publication.

Starting with 1.1.1 the bridge keeps the socket open for the remaining
22-second total budget, within Codex's 30-second hook deadline. A lost
connection retries with the same UUID and payload. The Host's bounded local
recovery journal stores process/workspace ownership, payload hashes, decisions
and timestamps, without command bodies. A retry must still prove both the same
live hook process and Agent instance, matching payload and conversation, and
current Yolo eligibility. Repeated receipts do not generate another native
response. The bridge emits at most one stdout decision. Failure falls through
to Codex's own approval policy.

The Host restores per-process Yolo overrides, including an explicit off, after
restart. A replacement process never inherits an override. An unresolved saved
approval restores a non-actionable notice with a Terminal entry; saved state
alone cannot inject input. Native conversation discovery retires an old
conversation's warning if `/new` happened while the Host was offline, while
keeping that process's Yolo choice. A fresh fallthrough retains ordinary manual approval
controls, but is not auto-approved later by a Yolo toggle. Legacy Codex bridges
also retain manual controls without keystroke auto-approval. Traex and other
agents retain their existing delivery contracts.

Native logs identify receive, Yolo decision, reply and completion times. Codex
0.177.4 does not include `tool_use_id` in PermissionRequest. For a unique matching
request, PostToolUse is correlated by conversation, turn, cwd, tool and hashed
input; the request-only Bash justification is excluded. Ambiguous identical
parallel calls remain unresolved until native turn completion. A reply receipt
never claims that a command has finished.

Isolated Codex 0.177.4 validation covers ordinary shell commands, multiline
shell functions and Code Mode's inner `exec_command`: all trigger the permission
hook before execution. Existing native dialogs opened before the bridge upgrade
still need manual handling; install/refresh the independent hook component and
reload trusted hooks or start a new native session for the new transport. See
[Codex PermissionRequest](https://learn.chatgpt.com/docs/hooks#permissionrequest)
for the native decision schema and precedence of other policy hooks.

## Independent skills and hook plugins

The Codex marketplace ships two native plugins. `ctrlx@ctrlx` contains skills.
`ctrlx-hooks@ctrlx` contains only lifecycle declarations and the stable
ingress bridge (1.1.1). Their versions advance independently. Skills-only
updates must not change the hook plugin tree or version.

Install/update checks both components through the native CLI, verifies the
marketplace source, and changes only missing or older components. It upgrades
the former monolithic `ctrlx` first so new sessions never register both sets of
hooks. An interrupted migration can be retried; it never reports success without
reading back both installed versions. Status shows both versions, and either
older component produces an update notice. A legacy single version also requires
the separate bridge. If only hooks remain, Settings shows a partial installation
with the hook version, keeps Uninstall available, and offers to restore skills.
Codex's configuration fallback recognizes either registered component when the
marketplace cannot be listed, but does not infer absence from a failed query.
Timeouts and malformed CLI output remain check errors even when plugin entries
exist in the native configuration. A failed command retains its diagnostic or
exit code; malformed marketplace JSON explains which query failed before either
plugin is replaced.
Uninstall directly removes the two marketplace-qualified IDs without listing
the marketplace source, so moving/deleting the original app cannot block it.
Both removals are attempted and real failures are reported.
Settings shows the successful uninstall directly; a failed removal still queries
and displays remaining components. A stale-source listing cannot overwrite a
confirmed removal with a check error.
The app does not write Codex's configuration or trust hashes directly.

At startup the Host atomically publishes `session-skills-root` beside its ingress
socket, pointing to the current app's shared skills directory. SessionStart reads
the three existing entrypoints there after forwarding its event. Neither hook
plugin contains skills or a copy of their text. A skills update can therefore
change SessionStart context without changing the bridge's plugin fingerprint.
Missing optional context does not stop event forwarding.

This separates future updates; an already-running conversation can retain the
old plugin configuration during the initial migration. Review/refresh it in
Codex, or use Codex's native plugin reload/resume if it has not discovered the
new source. Migration does not promise hot replacement of every old runtime.
Real hook changes still require the native trust flow.

Local acceptance used Codex CLI 0.167.0 and Claude Code 2.1.317 with private
HOME/configuration directories, native plugin caches and tmux sockets. Both
native installers upgraded skills while leaving the hook cache's bytes, inode
and modification time unchanged. Separate live sessions kept the same Agent
PID and delivered exactly one UserPromptSubmit receipt after a skills-only
update. Model endpoints were loopback fixtures; no user conversation was used.
The repeatable native installer check is opt-in:
`CTRLX_SPLIT_NATIVE_PLUGINS=1 ./scripts/unit-tests.sh -- --no-parallel --filter NativeAgentPluginSplitTests`.
The packaging/context regression is `python3 -m unittest scripts.tests.test_agent_skills`.
This evidence covers current local CLI versions, not every older running
conversation's initial migration or cross-machine distribution.

## Hook trust on launch

CtrlX-managed New Agent / project, Fork and recovery launches add
`--dangerously-bypass-hook-trust`. Recovery accepts the flag in a recorded
invocation and supplies it once if missing. It is independent of telemetry
export and applies to **all enabled hooks** in that Codex process, not only
CtrlX's plugin. It does not bypass command approvals or sandboxing, change
`config.toml`, or write persisted hook trust. New CtrlX zsh terminals apply the
same policy to manual interactive `codex`, `codex resume` and `codex fork`
launches through the shell integration described below.

Codex 0.177.4 can still show **Hooks need review** before a private
`--remote` TUI resumes a conversation. This also affects **Exit and Resume**
after a hook plugin update. The Host treats the `startup/hooks` terminal
signal as a request to check the pane. For a verified private resume with
the bypass flag, it sends Escape once if the original menu and default
selection are still visible and no user input intervened. The private server
keeps its invocation-only bypass. This saves no approval and leaves folder
trust, tool approvals and the manual `/hooks` panel alone.

An already-running Codex process does not acquire this invocation flag. After a
plugin update, CtrlX also does not treat the flag's presence in argv as proof
that the running hook configuration accepts the new plugin contents. The flag
does not persist approval, and runtime plugin validation can still require a
refresh. If it reports `plugin contents changed; hook approval required`,
use `/hooks` to review and trust the updated hooks in that session. This reloads
hook configuration when new approval is saved, without requiring the user to exit
the conversation. Already-saved approval alone does not refresh every running
conversation; see the multi-conversation case below. Settings
shows this guidance after a successful Codex install/reinstall; uninstall and
other agents retain the restart reminder.

### Approving changed hooks without leaving the conversation

Mac Host and Mac Viewer expose **Trust and Refresh Hooks** in a Codex tab's
context menu. iOS exposes it in the tab's **More** menu. Windows with multiple
Codex panes list each source pane explicitly. The action approves every pending
hook in that Codex runtime, including hooks from other plugins and configuration
sources; it does not restrict approval to CtrlX.

The Host requires an unambiguous supported Agent process, matching workspace
pane identity, an idle empty composer, no pending question or editor/draft, and a
running tmux server with enabled bracketed-paste mode, or an older server such
as tmux 3.6a that cannot report it. For missing mode metadata, `/hooks` uses
tmux's native `paste-buffer -p` and Return in one guarded queue; known enabled
mode retains the single-write submission. Explicitly disabled mode is rejected.
Panel keys and return-to-composer checks support both paths. The Host serializes
input through the shared terminal gate and rechecks the process and screen before
each mutation. It opens `/hooks`, sends `t` only after recognizing the root
`trust all` controls, then reopens the panel to read back persisted approval.
Both wide and compact `Active/Installed` tables are recognized, including a
wrapped panel description on narrow terminals. Refresh also recognizes the native
`UserPromptSubmit` detail page, selected index, source, command, trust and toggle
controls. Every navigation/toggle revalidates the exact captured screen before
sending its key; unknown layouts remain unsupported.
Successful operations return to the composer. Unknown layouts, takeover, process
replacement, or failure to confirm produce an error without retrying approval.
Only a recognized hooks panel in the same process is closed during cleanup.
Queued human input invalidates further toggles, but cleanup closes the native
panel before releasing that input, preventing an accidental hook toggle by Return.
Existing hook enablement is preserved by Codex's trust action.
Cached Working metadata leaves the menu available for a live check. A Working
session requires native completion evidence from the current process's single
writable rollout before each `/hooks` entry. The Host validates process lifetime,
file identity and conversation header, reads at most 1 MiB from a fixed EOF, and
rejects a partial/malformed trailing record or a newer native turn. It then
recaptures the composer and retains the busy-footer, form, draft and input-gate
checks. No cached conversation ID or history search can supply this evidence;
unverifiable ownership remains blocked. This does not force the session Idle.
Update both the Host and the operating Mac/iOS client for this repair entry;
older clients still disable it locally from Working metadata.
New Viewers hide this action on Hosts that
do not advertise `supportsAgentHookTrust`.

The result distinguishes **new approval performed** from **already trusted**.
Mac Host, Mac Viewer and iOS show feedback after the panel closes. New approval
is reported only after sending `t` and reading back persisted trust. This confirms
approval, not a subsequent successful hook execution. New clients additionally
request `refreshIfTrusted`; after a verified refresh the Host returns
`agentHooksRefreshed: true` alongside the existing `already_trusted` approval
status. Missing refresh confirmation never means success. Older Viewers omit the
request and retain approval-only behavior; older Hosts ignore it and new Viewers
show unconfirmed-refresh guidance. No new enum value breaks legacy responses.

In Codex CLI 0.165.0 and 0.166.0, approval saved by one conversation can leave another running
conversation using its previous hook configuration, while `/hooks` in that older
conversation reads the shared file and shows **Trusted**. For an explicit refresh
request, CtrlX navigates `/hooks` → `UserPromptSubmit`, finds an **already-enabled,
trusted CtrlX hook**, turns it off and back on, and reopens the panel after each
change to confirm both saved states before returning to the composer.
Native config writes refresh that conversation without restarting it. This does
not toggle foreign, managed, untrusted or initially disabled hooks. If no eligible
hook exists, the action reports why it cannot refresh.
The dedicated `ctrlx-hooks@ctrlx` source is recognized alongside the old
`ctrlx@ctrlx` source during migration. Approval and refresh feedback explicitly
leave subsequent hook execution unconfirmed. A fresh native hook receipt is
execution evidence; the panel's Trusted label and OTEL updates alone are not.

An upgrade can change the native bridge's versioned cache path while `/hooks`
reloads. Refresh reidentifies the same trusted handler after each reload and
uses that fresh selection for the next toggle and restoration readback. The
only accepted command change is a newer numeric version directory for
`scripts/hook.py` under the same CtrlX plugin cache and source; handler position
must also stay unchanged. A different source, cache, script, shell suffix,
downgrade or untrusted handler remains a manual-recovery case. Key presses still
require the exact captured source and command, including after an upgrade.
Complete native command continuations are read at their original value-column
indent, removing each row's trailing cell padding retained by the Host's
`capture-pane -p -e -N` before joining the fragments. Literal path spaces are
preserved. This parsed path is separate from the captured command used for
keypress identity checks. Truncated, incomplete or unsupported commands are
rejected before temporarily disabling the hook.

After a failed or ambiguous toggle, restoration first reads the persisted state
and only re-enables the same hook if it is disabled. Human takeover, changed
selection/process, an unknown panel, or unconfirmed restoration leaves a clear
manual-recovery error instead of sending blind keys or claiming success. Mac and
iOS Viewer requests allow 60 seconds for the native navigation and readback.

Maintenance commands (plugin installation, version/catalog queries), `exec` and
`review` are not automatically given this flag. Outside the supported shell
integration, users can pass `--dangerously-bypass-hook-trust` explicitly when desired.

## API Providers

Configure Providers in **Settings → Agents → Codex → Providers**. The built-in
`openai` Provider is the normal Codex login/configuration. A custom Provider
stores only `id`, `name`, `base_url`, `model`, optional `reasoning_effort` and
`environment_key` in `settings.json`; its credential is a Keychain item named
`agent-provider.codex.<provider-id>`. Credentials are never sent to Viewers or
written to recovery snapshots.

- Settings asks only for a display name and connection details. New Providers get
  an automatic stable ID; existing IDs and Keychain accounts are preserved when
  renamed. The list shows the name and Base URL, without exposing the ID. New or
  renamed entries must have distinct names within Codex, ignoring case and outer
  whitespace; unchanged legacy duplicate names remain editable.
- `default_provider_id = null` in `settings.json` defers to the active official
  subscription default in `~/.ctrlx/vault/accounts.json` (or keeps the CLI's
  current configuration when no managed default is saved). Setting `openai` as
  the global default via `ctrlx account use codex default` / Settings (or
  passing `openai` for a single launch) forces the official login even when the
  user's Codex config names another Provider; `openai:<shortID>` is accepted as
  a single-launch Provider ID and persisted as a global default in
  `accounts.json` (not `settings.json`).
- `reasoning_effort` is optional and overrides `model_reasoning_effort` for
  New Agent, Fork and recovery launches that use this Provider. Unset keeps the
  CLI configuration. Settings exposes `minimal`, `low`, `medium`, `high`,
  `xhigh`, `max` and `ultra`. An existing `none` override appears as
  **Saved override** and continues to apply until you save a different choice.
- Without saved Model Shortcuts preferences, custom Provider tabs hide None and
  show the other effort buttons. The current effort always remains visible,
  including None when it is active. This does not change the native catalog or
  claim endpoint support for any level. Explicit shortcut preferences remain
  scoped to the Provider ID and take precedence, independently of similar model
  names in other Providers.
- A custom launch passes `model_provider`, `model_providers.<id>.*`,
  `wire_api="responses"`, `requires_openai_auth=false`, optional
  `model_reasoning_effort`, a generated `model_catalog_json` and `--model` as
  runtime overrides. The catalog is regenerated from the installed CLI's
  `codex debug models --bundled` output at launch and contains only this
  Provider's model. It lets Codex's native `/model` command show the model and
  all `none` through `ultra` reasoning levels; `/model <model> --reasoning=<level>`
  is session-only, while the normal picker follows Codex's persistence rules.
  The generated file lives at `<stateDir>/model-catalogs/<provider-id>.json` and
  contains no credentials. The complete shell
  script is installed through tmux's stdin into a pane-scoped user option, never
  session environment, process arguments, command text, settings, Viewer
  messages or recovery snapshots. After login rc files run, a short fixed-size
  shell entry removes that pane option, decodes the script and runs it in a
  subshell. Credentials therefore cannot be truncated during slow shell startup,
  inherited by another window, or left in the persistent login shell after
  Ctrl-C or Agent exit. Workspace recovery uses the same per-pane payload path.
  Provider overrides require zsh, bash, sh, dash or ksh; other login shells fail
  explicitly.
- Native `codex resume <ID>` also needs the saved Provider ID in `config.toml`.
  On plugin startup and Provider settings saves, CtrlX synchronizes the
  non-secret `model_providers.<id>` definition through Codex's own
  `config/batchWrite` API to the default and additional configuration roots.
  Custom launches, Fork and recovery also ensure it exists in their target root.
  Editing models or the display name keeps the same ID. This does not change
  the native default Provider/model or persist the API key. Manual shell resume
  still needs the Provider's environment variable and the original `CODEX_HOME`;
  CtrlX launches continue to obtain credentials from Keychain. Deleting a CtrlX
  Provider removes its Keychain credential but leaves the non-secret native
  definition available for existing conversations. Remove it in Codex configuration
  when those conversations no longer need it.
- Forking preserves the source conversation's `CODEX_HOME`; only the copied
  conversation's Provider overrides change. This allows an official-login
  conversation to fork into a custom Provider (and the reverse) without moving
  or copying its rollout history.
- The Fork panel's **Current CLI configuration** target applies no Provider
  override. Choose a built-in or custom entry to force that Provider.
- Recovery records the non-sensitive Provider ID from
  `CTRLX_AGENT_PROVIDER_ID`, re-reads the current profile and Keychain value,
  and rebuilds the Provider arguments. Missing or deleted Providers fail with
  an actionable Settings error instead of silently falling back to official
  login.
- A manual launch that embeds `-c model_providers.*` definitions in its argv
  cannot be persisted safely or reconstructed from Settings. Automatic recovery
  therefore fails with a manual-resume message instead of keeping a dangling
  `model_provider` reference or silently selecting a same-named user config.
- Older Hosts omit Provider choices from plugin presentations; older Viewers
  omit the optional command fields. Both continue to launch the previous way.

## Manual launch in a CtrlX terminal

CtrlX-managed interactive launches explicitly use `--no-daemon`: New Agent,
project launch, Fork, workspace recovery, and the shell integration below.
`ctrlx ios run -- codex` also supplies this flag. Each Codex process owns its
backend and tool process ancestry, independently of telemetry or hook trust
settings. This does not restart an existing shared daemon or synchronize its
cached account with newly launched sessions.

In a newly created **zsh** terminal, type `codex` normally. The Host installs a
shell-local function after user startup configuration and adds the same ephemeral
interactive launch defaults as New Agent / project launch (`terminalLaunchArguments`):
`--no-daemon`, hook trust bypass, and optional OTEL arguments. `resume` and `fork`
receive both interactive flags; explicit flags are retained without duplication.
Help, version, maintenance and noninteractive subcommands receive neither
automatic hook bypass nor `--no-daemon`.
`auto_run` only governs UI auto-launch, not an explicit manual command.

- Applies to new sessions, New Terminal, ordinary split panes and the shell
  opened after a recovered Agent exits, including those
  created from a Mac Viewer or iOS. This requires updating the **target Host Mac**
  and creating a new terminal there; an iOS-only update cannot retrofit an old
  Host or existing shell. No initialization keystrokes are sent to existing panes.
- Active when the Host's Codex plugin is enabled. Hook trust is independent of
  telemetry; OTEL defaults additionally require telemetry opt-in and an available
  receiver endpoint. Settings/endpoint are snapshotted at shell
  creation; open a new terminal after changing them or restarting the Host on a
  different port. Existing shells and running agents are not rewritten.
- Preserves the user's original `ZDOTDIR`, login startup files, PATH, command
  arguments and exit status. No user shell files or `config.toml` are edited;
  authentication/session/skill locations are unchanged.
- Existing `codex` aliases/functions win. `command codex` or an absolute executable
  path explicitly bypasses the function. Such launches must supply their own
  daemon/hook trust/telemetry options if desired. The manual command uses the shell's normal Codex
  executable; Settings' command-path override still governs UI launches.
- An explicit `--remote ADDR` or `--remote=ADDR` suppresses automatic
  `--no-daemon`, preserving the user's selected endpoint. These connections
  remain outside CtrlX's supported process-local agent integration.
- An explicit `-c`/`--config` for `otel` or `otel.*` bypasses **all** injected
  telemetry defaults, avoiding duplicate UI overrides or mixing a user's exporter
  with the local endpoint. It does not disable hook trust bypass or `--no-daemon`
  for interactive launches. Arguments after `--` are treated as positional text.
- Unsupported shells (bash/fish/etc.) and explicit custom split commands retain
  their original startup behavior. Use New Agent for instrumented Codex launches
  in those shells. Claude retains its existing environment-variable integration.
- Startup files are tiny content-addressed files under the per-user temporary
  `ctrlx-shell-integration` directory, created off the UI actor with private
  permissions. Failure to prepare them falls back to an ordinary terminal.

Tests use real zsh plus an argv-printing fake Codex, and an isolated tmux server;
they do not call a model or alter the user's running sessions.

## Project discovery
Scans `~/.codex/sessions/` (or `$CODEX_HOME/sessions/`) date-partitioned rollout
`.jsonl` files, extracting `cwd` + `started_at` defensively (trap-free), producing
`[AgentProject]` tagged `pluginID="codex"` (no `configDir`). An FSEvents watcher on
`~/.codex/sessions/` (debounced) drives `refreshProjects()`.

## Pane ↔ session correlation (core-internal, spec §12)
Codex keeps `~/.ctrlx/codex-sessions/<tmux_pane>.json` (`{session_id, cwd,
started_at}`), written on a session-start event that carries a `TMUX_PANE`. When a
later frame omits the pane, the core resolves it by `session_id` from this store.
The app does not know about this file. A non-default `PluginEnv.stateDir` stores
these records in its own `codex-sessions/` subdirectory, so isolated Hosts cannot
reconcile or remove each other's records when tmux pane numbers overlap. The
default installed Host keeps the legacy location above.

## Ingress bridge (install)
`install()` registers the bundled marketplace with `codex plugin marketplace add`
and installs `ctrlx@ctrlx` through `codex plugin add`. `CodexCLIInstaller` validates
the marketplace source and installed version; reinstall uses the native CLI to
refresh the plugin cache, including same-version content changes. The Agent-side
plugin under `plugin/codex/ctrlx/` owns the hook declarations and bridge. Updating
any plugin content can invalidate Codex's saved hook trust; launch behavior and
the in-session recovery instructions are described above.

## Raw hook → `PluginEvent`
Codex routes through the same `HookAction.from` parse as Claude, so the mapping table is
identical to `docs/plugins/claude-code.md` (working/attention/notification/responseRequest/
appActions) — including the shared pre-parse subagent drop
(`CommonHookFields.droppableSubagentEventName`): Codex's bridge forwards
SubagentStart/SubagentStop, so the same `agent_id` filter applies here. With these
differences:
- The reused `HookEventMessage.buildNotification()` is fed `agent: .codex`, so notification
  copy reads "Codex …".
- `tmuxPane` is resolved via the frame, falling back to the correlation file by `session_id`.
- `contextProjectDir` comes from `CODEX_PROJECT_DIR` when present, else the payload `cwd`.
- `SessionStart` after context compaction refreshes conversation identity while
  preserving the current turn state.
- Guardian (auto-review) posture suppresses permission notifications AND forms — see below.
- `tool_input` decoding is tolerant (#717): MCP payloads carry the tool's RAW arguments
  (no `{server, tool, input}` wrapper), so `ClaudeCodeTool.decode` recovers server/tool
  from the `mcp__<server>__<tool>` name, and ANY surprising `tool_input` shape degrades
  to `.other` instead of failing the frame — a dropped `PermissionRequest` would be a
  real TUI prompt with no notification and no form.

## Guardian (auto-review) posture (#585)

When Codex runs with `approvals_reviewer = "auto_review"` (legacy spelling
`guardian_subagent`) and an `on-request`/granular approval policy, tool approvals are
decided by Codex's guardian subagent, never the user: the `PermissionRequest` hook fires
*before* guardian routing, the guardian's outcome is a binary allow/deny with no TUI
prompt, and the next hook the core sees is `PostToolUse`. Surfacing the request would be
worse than noise — remote Approve/Deny is keystroke injection into a TUI prompt that
doesn't exist (it would type into the composer or Escape-interrupt the turn), and the
`awaitingPermission` state would linger for the whole tool runtime.

So `CodexTranslator.isGuardianHandled` suppresses **both the notification and the form**,
translating the event to plain `working`, when ALL of:
- the session's EFFECTIVE reviewer is `auto_review`/`guardian_subagent` (live file value
  gated by the session's start snapshot — see below);
- `permission_mode == "default"` — under `"bypassPermissions"` (policy `never`) guardian
  routing is off, so a hook firing at all means a REAL user prompt follows; a
  missing/unknown mode also fails safe to notifying;
- the tool is positively identified as guardian-reviewable (`isGuardianReviewable`):
  `Bash` (Codex serializes its whole shell family under this hook name) or
  `apply_patch`, plus the namespaced `mcp__…` family as future-proofing — verified
  against codex-rs, these are the only `tool_name`s its approval orchestrator emits.
  This **fails closed**, deliberately unlike the yolo path's fail-open
  `isYoloAutoApprovable`: an unknown or missing tool name notifies, so a future
  prompt-style tool can never be silently suppressed while a real TUI prompt waits.

**Primary source — the rollout's `turn_context` (codex ≥ 0.146, #717):**
`CodexRolloutPostureReader` reads the LATEST `turn_context` record from the hook's
`transcript_path` on every permission request. codex ≥ 0.146 persists
`approvals_reviewer` + `approval_policy` into every `turn_context` record — written
when a turn spawns, from the same context that routes that turn's approvals — so this
is exact per-session ground truth. It resolves `.autoReview` only for
`auto_review`/`guardian_subagent` under the guardian-routing `on-request` policy
(`untrusted`/`on-failure` route approvals to the user even with `auto_review` set);
any other present value fails safe to `.user`. Crucially it survives **resumes**:
codex fires NO `SessionStart` hook for a resumed thread, and before #717 the snapshot
fallback below reconstructed from timestamps — permanently "ambiguous" for any thread
older than the last `config.toml` write — so every guardian-approved request of a
resumed session notified. It also attributes mid-session "Approve for me" toggles to
the toggling session (the fallback can only fail safe to notify-noise), lagging at
most one turn (a mid-TURN toggle shows up in the next turn's record).

**Fallback — fresh-read file gated by the session's start snapshot** (rollouts with
no `turn_context` reviewer signal, i.e. pre-0.146 codex or a missing/torn rollout):
`approvals_reviewer` is a GLOBAL file but a PER-SESSION runtime value. Codex loads
`config.toml` once at session start; a TUI "Approve for me" toggle sends
`override_turn_context` to the toggling session only while persisting the new value
globally (codex-rs `event_dispatch.rs`, `UpdateApprovalsReviewer`) — other live
sessions keep their start-time posture. So the core keeps a per-session **snapshot**,
captured from `config.toml` when the session's `SessionStart` hook arrives (the same
moment Codex loads it), and `CodexConfigReader` re-reads the file **on every permission
request** (rare, human-paced, tiny file — no watcher, no cache). Suppression requires
the fresh value AND the snapshot to agree on `auto_review`:

- agree on `auto_review` → suppress (single-session use, and every session started
  after the latest toggle);
- agree on `user` → notify;
- disagree → SOME session toggled and the toggler cannot be attributed → fail safe to
  notify. A still-`user` session can never have a real prompt eaten; the cost is
  notify-noise for still-guardian sessions until the file returns to their snapshot
  value (suppression self-heals) or they restart.

If the app launches mid-session (no `SessionStart` seen), the snapshot is
reconstructed from timestamps: `config.toml` unmodified since the session's rollout
file was created → the current value is what the session loaded; otherwise ambiguous →
notify. Session ends (the pane poll, or a `SessionEnd` hook if one ever appears) drop
the snapshot.

The scanner is tolerant but every ambiguity degrades toward `user`
(notify-anyway): missing file/key, unknown values, unterminated quotes (torn writes),
and assignments hidden inside multi-line strings all read as `user`. Profile overrides
are honored in both spellings (`[profiles.<name>]` sections and dotted
`profiles.<name>.approvals_reviewer` keys); inline-table profiles are invisible (Codex
never writes them).

**Per-root attribution:** each event is attributed to its CODEX_HOME root (default +
`additional_config_folders`) via its `transcript_path` (the rollout lives under
`<CODEX_HOME>/sessions/`). Suppression requires positive attribution — no
`transcript_path`, or one under an untracked root, resolves to `user` so a
misattributed session can never eat a real prompt. Both sides of the prefix match are
symlink-resolved (`/var/…` vs `/private/var/…`).

**Permission-mode chip (#718):** the mode chip the UI renders is seeded from the hook
channel's Claude-compatible `permission_mode`, which encodes only the approval-POLICY
axis (`on-request` → `"default"`) — so under guardian posture it read "Default" while
every approval was being auto-decided. `CodexTranslator.effectivePermissionMode` folds
the resolved posture in: `"default"` + `.autoReview` → `"auto"` (the chip already
rendered as "Auto" for Claude); every other value passes through (`bypassPermissions`
keeps its loud chip, `nil` stays `nil`). To feed the per-tool events that carry a mode
without reading the rollout file per tool call, the core caches the last resolved
posture per session (`reviewerPostures`): `SessionStart` / `UserPromptSubmit` /
`PermissionRequest` resolve fresh (session birth, turn boundaries — so the chip heals
from a toggle with ≤ one turn of lag), `PreToolUse` / `PostToolUse` / `Stop` reuse the
cache.

**Unchanged:** Ctrlx's per-pane yolo toggle, the dispatcher auto-approve path, and
Claude Code's `PermissionRequest` handling.

**Known blind spots:** on codex ≥ 0.146 the turn_context read closes the former `-c
approvals_reviewer=...` override, profile-overlay, MDM-constraint, and hand-written
`untrusted`/`on-failure` + `auto_review` blind spots (they all materialize in the
turn's persisted context); what remains is the ≤ one-turn lag of a mid-TURN toggle
(the next request in the SAME turn still follows the previous record — for a toggle
ON that's transient notify-noise; codex applies overrides at next turn spawn, so the
record matches actual routing) and a future `granular` approval policy reading as
`.user` (notify-anyway) until its serialization is known. On pre-0.146 codex the v1
fallback blind spots still apply: `-c` overrides and v2 `<name>.config.toml` profile
overlays aren't visible in `config.toml` (degrades to notify-anyway when they enable
guardian); MDM `allowed_approvals_reviewers` constraints; `untrusted`/`on-failure` +
`auto_review` would wrongly suppress (no TUI preset produces that combination); a
toggle within the sub-second window between Codex loading `config.toml` and the
`SessionStart` hook arriving snapshots the post-toggle value.

## Session end (no `SessionEnd` hook)
Codex CLI exposes no `SessionEnd` hook event (verified absent from the 0.136 binary;
its hook vocabulary is SessionStart, UserPromptSubmit, Pre/PostToolUse, PermissionRequest,
Pre/PostCompact, SubagentStart/Stop, Stop, Notification). So the core can't learn from a
hook when a session ends. Instead it runs a **process-exit monitor**: a ~5s poll
(`CodexPluginCore.pollSessionEnds`, macOS only) that asks the host which panes still run a
`codex` process (`PluginHost.agentPanes()` → `TmuxService.detectAgentPanes` scoped to the
plugin) and compares against the recorded sessions (`CodexSessionCorrelation.allPanes()`).
When a recorded pane's process has exited, the core `host.emit`s the same
`.sessionEnded(closePaneEligible: closePaneOnSessionEnd)` the hook path would have produced,
reusing the app's session-removal (row reverts to the terminal glyph) + yolo-reset +
poll/grace/`killPane` handling. The `ps`-walking
`agentPanes()` is only called while there are recorded sessions. On its first tick the
monitor reconciles correlation files left from a prior app run (process already gone) by
dropping them silently rather than reporting a stale end. Because an end is emitted only
once the process is genuinely gone, that *is* the clean-exit condition, so `closePaneEligible`
folds in the pref exactly as the hook path does.

Cancelling a turn or encountering an error such as an unsupported model can
leave the CLI running without delivering a Stop hook. On its next agent
reconciliation (normally within ten seconds), the Host returns Working to Idle
when the live process's writable rollout confirms that the latest submitted turn
ended with `turn_aborted` or a completion record carrying a non-empty error
(either an object `error.message` or a plain string `error`). The Host
reads backward in chunks to verify the turn boundary, including for turns with
large attachments or pasted text. The conversation remains open, and this state
correction emits no completion notification.

## Response delivery
Legacy hook forms use `deliverResponse` → `sendText`/`sendKeys`. Native
`request_user_input` and `request_user_input_async` questions use
`PluginQuestionAnswering`: the core retains the hook's full question/option
context, while the Host supplies serialized, process- and request-bound screen
capture and input. Chat reuses the shared structured form without changing the
Agent's working state. The driver recognizes the shaded native question surface,
matches its question and option labels, and checks the empty answer/notes editor.
Each navigation, bracketed paste and submission rechecks the live surface. A
changed request, existing draft, ambiguous prompt or unknown binding requires
Terminal. No response is retried automatically. Partial async replies keep the
remaining questions pending; tool `accepted` still does not resolve them.

Async question search follows the native next/previous hints, including when a
complete Chat form is submitted while a later question is selected. It navigates
only known, empty question surfaces and verifies each change before proceeding.
Async queue progress (`1 of 2`) is excluded from title matching. Async titles
and option labels are matched against their rendered inline Markdown text;
synchronous prompts retain their literal punctuation. After a single paste, the
driver verifies either the visible literal draft (which may scroll) or a new
native `[Pasted Content N chars]` element with this answer's Unicode scalar count.
The verified screen is checked again before Return; an existing or mismatched
paste element never authorizes submission.

Codex Chat history projection version 2 includes question calls and converts
complete, correlated `send_user_message_question_reply` envelopes into readable
question/answer text. Ordinary text and malformed envelopes remain unchanged.
History is display-only and cannot create an actionable form.

### Collapsed Questions auto-expansion

Mac Host, Mac Viewer and iOS share the `CodexQuestionPrompt` recognizer. It accepts
`shift + ←`, `shift+←`, `shift←` and macOS's `⇧←` followed by `to answer`.
Case, whitespace and an optional single `+` are presentation-only; `Left` is an
anticipated alias for `←`, not a claim that every Codex version renders it.
The current platform labels are defined by
[Codex's key-hint renderer](https://github.com/openai/codex/blob/main/codex-rs/tui/src/key_hint.rs).
The known queue header, question count/optional age and answer hint may wrap or
share a line, but must remain in that order within the eight rows before the
empty live composer. Other bindings, partial hints and unrelated text fail closed.

Existing draft/cursor/focus/scroll guards, 350 ms stability checks and Host-owned
deduplication still apply; the actual key remains `S-Left`. No polling or extra
process detection is added. Update both Host and Viewer for the newly supported
presentation formats; older peers safely leave an unrecognized footer manual.
No SwiftTerm or Relay change is needed.

## Crash model (spec §13)
Rollout-file parsing MUST stay trap-free.
