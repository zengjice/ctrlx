# Antigravity CLI integration

CtrlX bundles `antigravity` for Google's **`agy` CLI**, not the Antigravity IDE or
Gemini CLI. Automation is admitted for stable **agy 1.5.x and 1.6.x**;
native validation includes **1.5.27** and **1.6.0**. Python 3.9+ is required by the hook adapter. The expanded capabilities
below require bridge **0.2.2**. Update the native CtrlX plugin after updating
the app; agy 1.5.27 reloads its hooks and rules on the next turn without a restart.
Older native versions may require a restart at a safe task boundary.

CtrlX-managed 1.6 launches, Resume and Fork select `--no-server` and the
invocation-only setting `agentViewOnStart: false` to keep a single-conversation UI
in its own verified process, even when native settings enable shared-server or
Agent View startup. 1.5 launches retain their original options. These 1.6 options
are removed when restoring onto 1.5.x. Shared-server, Agent View and remote-agent invocations
remain native-terminal operations; they do not inherit standalone restart authority.
Version verification happens before Exit and Resume stops the old process or Fork
mutates native history. Unknown release series and prerelease/build suffixes stay
unsupported, and errors report the detected version.
Configured command names are resolved against the Host's effective PATH before
the same executable is checked and launched.

Resume and both Fork variants require source startup arguments to establish both
`--no-server` and `agentViewOnStart: false` in its final inline settings override.
A unique verified conversation lock also exists after selecting an Agent View
conversation, so that lock alone cannot establish standalone mode. The legacy
exception requires a 1.5 version bound to the running process. The Host first
compares its mapped vnode with the disk file around the version query. If an
upgrade replaced the executable, the Host can instead verify the original native
startup log still held open for writing by that PID/incarnation in its effective
Gemini root. Its file identity, creation time and startup PID must agree; shared
write permissions (including ACLs) are refused. The startup header must be unique
and contain exactly one complete version record. A matching log with missing,
repeated or mixed-startup records vetoes the fallback even if another log is valid;
clearly unrelated startup logs are ignored. Conflicting versions are also rejected.
This permits the existing 1.5 conversation
to resume on 1.6 with the standalone flags above, without replaying its input or
changing the source database. A 1.6 log, failed verification or old descriptor
cannot grant the legacy exception. Unproven sources
must be resumed in their original terminal, with a reason shown before exit or
Fork side effects. Saved descriptors retain proven source versions and are
rechecked at consumption, independently of the target CLI version. Explicit `agentview`/`server` subcommands remain
ineligible after `--` as well as before it.

Plugin 0.2.4 refreshes the always-on file reference rule. Use inline code
with both angle brackets, for example `<repo:outputs/movie.mp4>`. List files
one per line outside tables. Without the backticks, agy can hide the brackets
and truncate table links. The updated CtrlX terminal also recognizes complete
underlined targets. Explicit reinstall refreshes same-version native skills.

## Available capabilities

- Agent discovery (`agy` process), launch, settings and native plugin installation.
- Native conversation identity from authenticated hook ingress; explicit user
  inputs use the native `step_index`, not the model invocation counter. Native
  `SYSTEM_SDK` message injection stays within that input; `USER_IMPLICIT` child
  inputs remain isolated.
- Recent-project discovery retained across Host restarts, and native token usage
  (input/output/cache-read) via PostInvocation. No estimated cost is invented.
- Working/completed/error state, ordinary completion notifications and the shared
  workflow notification policy. A Stop with `fullyIdle: false` stays working.
  Success and failure Stops wait for the native conversation summary to become
  idle after all Stop hooks have decided, and verify the final native step.
  Native terminal errors are also checked against their persisted error record.
  Hook-requested continuation cannot prematurely finish or fail a workflow.
- Native `ask_question` events produce question notifications and pending-question
  marks on Mac and iOS, including Workflow-owned Agents. Tap to open the native
  terminal and answer there. Bridge 0.1.4 subscribes to the tool's `PreToolUse` and
  `PostToolUse`, deduplicates by conversation/turn/call, and clears only the matching
  question on tool completion (including cancellation). Continuation or a verified
  final Stop also tells the Host to clear the current session's questions, including
  when a Sidecar restart lost both the pending call IDs and the completion hook;
  the Host clears only questions with earlier source sequences, preserving the
  next turn's question if an old Stop is dispatched late.
  A Stop with pending work does not clear questions. Bridge 0.2.0 additionally exposes
  verified remote answer forms as described below, preserving native policy.
  Update the Host, reinstall the native
  CtrlX plugin; 1.5.27 reloads subscriptions on the next turn, while older CLIs
  may need a restart.
- Text Agent messages and workflows, including explicit completion and loop
  approval, with exact input and final Stop/native transcript corroboration.
- Native model discovery (`agy models`) groups its declared effort variants into
  separate Model and Effort controls. The native status line identifies both
  active choices. Switching sends `/model` with the exact native variant ID and
  waits for both fields to match; no prompt or `/effort` command is injected.
  Fixed-effort models have no Effort buttons. Model IDs, names and available
  efforts come from the native catalog.
  The Mac/iOS Fork panel displays the native model family name (for example,
  `Gemini 4 Neon`) alongside the source effort. Its internal canonical `-low`
  family ID does not select low effort: Fork resolves the source effort to the
  exact native variant (for example, `gemini-4-neon-xhigh`).
  Existing workflow variant IDs remain valid: an omitted effort preserves the
  ID's native variant, while an explicit effort takes precedence.
- Exit and Resume / workspace recovery using `agy --conversation`, preserving
  verified model, effort, mode, agent and safety options. A custom
  `ANTIGRAVITY_GEMINI_DIR` is retained. Recovery verifies the native SQLite file
  before allowing the original process to exit.
  An idle Resume does not need to submit another message to register its native
  identity. The Host verifies the new process's unique locked native presence
  handle in its effective Gemini root and saves the current PID/incarnation.
  Recovery remains pending when ownership or the identity write is unavailable;
  it never substitutes the launch arguments for current-session evidence.
- Per-pane YOLO mode uses the native `PreToolUse` hook decision `auto_approve`.
  The updated Host verifies the hook process, current conversation and pane, waits
  for earlier ingress updates, then reads that pane's current YOLO setting. Each
  tool call gets a fresh decision; disabling YOLO restores native policy. Explicit
  Ask/Deny and administrator rules remain enforced by agy, and `ask_question`
  keeps its native interaction. A missing/old Host or unverified identity never
  grants approval. Bridge 0.1.5 is required: update the Host, reinstall the native
  CtrlX plugin; restart an older CLI at a safe task boundary if needed.
  The initial Hook reply cannot answer an already displayed permission dialog.
  A verified dialog can be answered through the remote form introduced in bridge 0.2.0.
  In native `auto` mode, agy can run its safety classifier after the hook and
  ask again, either without a verdict or with a concrete reason such as publishing
  a remote default branch. The Host recognizes this auto-review from the pending
  native step-format-0 record, including its cause,
  exact conversation/step/tool call, original command and decision history.
  It also requires a single pending native permission and the complete displayed
  reason and command to match that record (including ordinary terminal wrapping).
  With current YOLO enabled it uses the existing verified native menu to approve
  **once**, after re-reading that record and checking the unchanged menu. It never
  selects a conversation or persistent allow rule. The native record and current
  YOLO setting are rechecked before delivery; a moved cursor or amended menu stays
  manual. Explicit Ask/Deny and administrator rules, force-ask hooks,
  truncated/multiline commands, unknown record formats and missing evidence remain
  manual. Terminal text alone cannot authorize this fallback. A refused
  or stale delivery retains the manual form and notification.
  Permission-menu discovery follows the current tool request rather than
  expiring after 15 seconds; polling slows after that initial interval. Matching
  completion/cancellation, a new turn, a verified process replacement/exit or
  plugin shutdown ends it. Native completion/answer evidence can retire the
  watcher when a completion hook is lost. Unavailable process/native evidence
  is preserved as unknown. The existing question-notification fallback is unchanged.
- The installed native plugin includes CtrlX CLI, file-link, Swift build queue,
  browser, iOS and visual-explainer adapter skills from the application's
  bundled skill source.
  Version 0.1.2 also generates an always-on `rules/AGENTS.md` from the shared
  file-links skill body (version 0.2.20 adds `swift-build`, and version 0.2.21
  adds `ctrlx-visual-explainer` with a relative pointer to its bundled helper
  script), using the Host's `session-skills-root` pointer beside its ingress
  socket. The sidecar's own marketplace directory is not the shared skill
  source. Local-file, image/QR output, default queued Swift build, and zero-CDN
  visual-explainer routing guidance therefore load without the model having to
  choose a skill. Temporary preview images must be copied into the active
  workspace before emitting a `repo:` reference.

The main Swift adapter is `AntigravityPluginCore`; the sidecar owns installation
and event translation. Mac and iOS use the existing shared Host protocols.

## Setup

1. Install `agy` using Google's installation instructions, then complete its
   initial terminal setup and login yourself.
2. In CtrlX Settings → Agents → Antigravity CLI, select Install. CtrlX finds `agy`
   on the Host's PATH, then checks `~/.local/bin/agy` when PATH has no match.
   Availability checks, plugin installation and New Agent use the same executable.
   Set Command Path for another installation; explicit custom commands take
   precedence and are never silently replaced by the default installation.
3. Submit a normal prompt to confirm the plugin and native conversation before
   starting an automated workflow. On agy 1.5.27, installation/update is picked up
   on the next turn; restart an older CLI at a safe task boundary if needed.

For the always-on output guidance, update the plugin from the updated Host.
Updating only the App does not rewrite a cached native plugin. Private agy 1.5.27
acceptance verified that the same live process loads updated hooks and rules on
the next turn; this does not rewrite the instructions of an already running turn. This uses Antigravity's
[native plugin rules](https://antigravity.google/docs/build-plugins/#rules);
it does not modify workspace or global instruction files.

The CtrlX Plugin status row offers Check, Update and Uninstall, like Codex and
Claude Code. Check compares the installed native plugin with the version bundled
in the running CtrlX app; it does not check or update the agy executable. Startup
also checks enabled Antigravity configurations for an older native plugin.
Update replaces an older cached native plugin and verifies the installed version;
an equal or newer version is retained. agy 1.5.27 loads updated hooks and rules on
the next turn. Restart older versions at a safe boundary if their native loader
does not refresh. Updating CtrlX alone does not update a cached native plugin.

Install/Update/Uninstall use `agy plugin` and the native `ctrlx` plugin name. They do not
rewrite the user's hooks/settings JSON or change permission policy. Additional
configuration directories are **Gemini roots** (the value of
`ANTIGRAVITY_GEMINI_DIR`), not workspace directories.

### Diagnosing delayed state updates

Bridge 0.1.3 records content-free timing automatically. Update the Host, reinstall
the native CtrlX plugin to collect the full chain (older CLIs may need a restart); updating only
the Host adds receive/processing diagnostics for existing bridges but cannot add
their earlier send timestamps. Do not restart a running task just to collect logs.

- Hook records: `~/.ctrlx/state/plugins/antigravity/logs/hook-timing.jsonl`, beside
  the configured ingress socket's state root. They record start, sending, sent, receipt
  ACK, errors and early-return reasons, including missing turn evidence and an
  invocation/step mismatch. The log rotates at 1 MiB with one previous file;
  files are private (0600). Lock contention or write failure skips logging rather
  than delaying the hook.
- Host records: `ctrlx plugin logs antigravity --lines 200`. `hook_timing` entries
  record receive, enqueue, processing, translation/defer, rejection, state
  application and dispatch completion. State application is stamped immediately
  after updating Host state, before Viewer pushes. These use the existing bounded
  plugin log (5 MiB plus one rotated file), with asynchronous writes.

Join records by `conversation`, `pane` and `sequence`. `unix_ms` is wall-clock
milliseconds; `elapsed_ms` and `host_elapsed_ms` use monotonic clocks for their
respective process stages. Sort by the recorded times, not file append order.
The frame's `hook_sent_unix_ms` is stamped before serialization/forwarding;
the local `sent` record confirms `sendall` returned. Use those distinct stages
to separate preparation, socket forwarding and receipt.
An ACK proves enqueueing, not state application; dispatch completion does not
prove that a remote Viewer rendered the update. A native HTTP log entry likewise
does not establish when a Hook was sent. Timing records contain only fixed stage/reason
names, IDs, counters, timestamps and state kinds: no prompts, replies, transcript
paths, model requests or credentials. Diagnostics never authorize an event or
change the Agent's state/acceptance rules.

An ignored PostInvocation is normal because it reports usage without changing
state. SessionStart can lack an explicit input: bridge 0.2.1 forwards its verified
conversation identity without inventing a turn, Working state or task receipt.
It schedules an immediate native-state scan instead of waiting for the normal
process scan interval. A deferred Stop still waits for final native evidence.
Diagnose a missing Working update using PreInvocation.

### Terminal display and manual launch

CtrlX New Agent, Resume and Fork pass `--settings '{"altScreenMode":"always","showFeedbackSurvey":false}'`
so each interactive session opens a fresh full-screen buffer, suppresses the
periodic CLI feedback survey prompt, and restores the shell on exit. This is a
process-local override; CtrlX does not edit the native settings file or clear
terminal history. See the native
[rendering modes](https://antigravity.google/docs/settings?tab=cli#visual-rendering-modes).

With the Antigravity plugin enabled, newly created **zsh** terminals also install
a shell-local `agy` function after user startup files, like the Codex integration.
Plain `agy`, `agy -c` and `agy --conversation …` receive the same display override.
Explicit `--settings` arguments, help/version, maintenance commands and print
mode pass through unchanged. User aliases/functions take precedence;
`command agy` and absolute executable paths bypass the function.

Update the target **Host Mac** and open a new terminal to use this integration.
Existing shells are not rewritten; other shells and custom split commands keep
their original behavior. Recovery accepts the display-only inline settings and managed Gemini selector,
but still refuses arbitrary inline settings or settings files that may hold secrets.

### Startup folder-trust confirmation

When CtrlX initiates an `agy` launch or resume (New Room, New Agent, Handoff,
Native Fork, Workflow runtime role creation, Orbie/Orbiter creation, Role
Recovery, or manual/automatic Exit and Resume), the Host can automatically
confirm Antigravity's complete `Do you trust the contents of this project?`
prompt by sending a single `Enter` in the alternate screen when `> Yes, I trust
this folder` is already selected. CtrlX never edits `settings.json` directly and
never sends arrow keys to change selection.

Safety boundaries:
- Requires standalone process verification (`--no-server` and final inline
  `agentViewOnStart: false` on `agy 1.6.x`, or process-bound version proof on
  `agy 1.5.x`) and exact launch/fork/resume conversation UUID matching.
- Pins the intended launch directory's `(device, inode)` before starting and
  rechecks owner-only permissions, `O_NOFOLLOW`, absence of non-owner writable
  ACLs, and exclusion of the user's home directory itself before sending `Enter`.
- Revokes confirmation permanently for that launch on any screen/resize/copy-mode/
  process/directory mismatch, human terminal input, or caller timeout/cancellation
  (e.g. 20s Handoff deadline or 45s Workflow provisioning deadline).
- Manual `agy` launches in ordinary shells, first-run theme/terms onboarding,
  login prompts and tool permissions remain manual.

## Expanded native support (plugin 0.2.0)

- Mac and iOS can select Antigravity for Orbie and new Orbiters. Existing
  single-active-Workflow and verified process/conversation rules still apply.
- Dashboard reads native subscription quota pools through `agy usage --json`.
  Quotas remain configuration-scoped: the CLI does not supply a stable account ID.
- Agents settings can install, update and repair the official agy CLI, and choose
  a default native execution mode (`auto`, `accept-edits`, `plan`) and agent name.
  These launch defaults also apply to launches requested by paired Viewers.
- Native PNG/JPEG input supports screenshot/annotation recipients and Workflow
  attachments. A Workflow verifies the native media count before submitting text.
  An existing draft or attachment blocks automatic delivery.
- Native Fork requires **agy 1.5.26+ in the 1.5 series or 1.6.x** with ACP Fork support.
  ACP creates the child; CtrlX never copies or edits the vendor database. New
  tabs, other directories and Worktrees reuse the existing Fork destinations.
- Native questions expose single/multi-select and write-in forms (including combined multi-select/custom answers) when the exact
  current TUI question can be verified. Command/file-creation/file-edit permissions expose allow-once
  and deny after the real native permission menu appears. Remote responses keep
  their request ID and recheck the native menu; explicit native Ask/Deny policies
  retain precedence over YOLO. Unknown menus stay in the terminal. Bridge 0.2.2 also verifies narrow/wrapped question
  text, including words split across lines. Command permission forms offer native
  conversation/persistent-rule choices only when their complete scope is visible.
  They recheck the command/diff and native option text before any keystroke; an
  amended or unrecognized menu must be answered in the terminal.
  A verified native `CANCELED` tool step retires its matching permission monitor
  even without PostToolUse/Stop, allowing normal native-state reconciliation.
  Pending permissions and mismatched tool/conversation records remain protected.
- Recent project discovery reads the native summary database even when no CtrlX
  Hook has cached that project. Tool activity exposes bounded command/file names,
  never raw command arguments, tool output or model reasoning.
- A native summary can restore Working before model execution Hooks arrive.
  Host observations require an observed default configuration or an explicit kernel-verified Resume of the recorded conversation, the same live runtime, and a matching latest explicit input in the native transcript.
  Unknown/busy metadata preserves the existing state.
- Ordinary replies can recover a lost Stop from a stable latest native turn and
  a fully idle summary, after native Hook continuation decisions. Workflow success
  still requires its existing Stop/explicit completion path. Native cancellation
  additionally checks the latest TUI interruption when no Stop was emitted.

## Tools, commands and native authentication (plugin 0.2.2)

- Native `agy` process ancestry now supports CtrlX Browser and Agent-owned iOS
  Simulator commands, including nested tool children. The nearest recognized
  Agent owns the resource; PID reuse, unrelated processes and generic executables
  named `cli` cannot borrow that ownership. AGY launches directly as `agy`;
  `ctrlx ios run -- codex` and `--no-daemon` remain Codex-specific.
- The Commands panel exposes only native-verified AGY commands. Model, effort,
  usage, permissions, hooks, plugins, artifacts, tasks and native Credits are
  available alongside session commands. `/plan `, `/goal ` and `/rename ` insert
  an argument prefix for the user to finish; they do not submit an empty task.
  Native Credits may be unavailable for the current authentication method.
- Settings → Agents → Antigravity CLI can choose Current native CLI configuration,
  Gemini API key, or Application Default Credentials (ADC). Save/remove the Gemini
  key explicitly; it remains in this
  Host's Keychain. The selector alone is persisted in plugin settings. Native
  configuration keeps existing sign-in/settings; the Gemini option passes only
  the nonsecret native selector in argv and the key in the process environment.
- New Agent and cross-Agent handoff expose the authentication choices to Mac/iOS
  clients. Resume and inherited Fork preserve the source choice and reload a
  rotated key from Host Keychain; missing credentials fail before exiting or
  cloning. An unmanaged inline Gemini configuration cannot silently adopt a
  managed key. ADC uses the native Google credential resolver and renewal; CtrlX
  preserves only the credential file/config location for Resume and inherited Fork.
  Configure ADC on the Host before choosing it. Automatic recovery requires an
  absolute credential-file path when GOOGLE_APPLICATION_CREDENTIALS is set. Model discovery uses the running process's key, not a newer saved
  key intended for future launches.

- A distinct **Local round** metric measures Host-confirmed submission to confirmed
  end for the same process, conversation and native input. It includes tools and
  permission waits, is not native first-token latency, and is omitted when either
  endpoint is missing. Late or duplicate events cannot finish a newer turn.
- Native `edit_file` has its own two-choice approval menu. Overwrite and append
  use the observed `write_file` menu. Denial interrupts the turn; no separate
  native denial-with-feedback input was found, so remote custom feedback stays hidden.

## Managed Google Accounts, Tier-3 CtrlXVault & Same-Root Fork (plugin 0.2.17)

- **Multi-account Google subscriptions**: `ctrlx account add antigravity <alias>` (and Settings → Agents → Antigravity → Subscription Accounts) allocates `~/.ctrlx/a/gN` (`google:gN`), verifies empirically that the target `agy` binary honors both `--gemini_dir` and `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` without touching `~/.gemini` or macOS Keychain, checks duplicate logins, installs CtrlX hooks into each managed root, and reports per-root quotas with before/after login identity verification. Default `~/.gemini` (`google`) remains untouched (macOS Keychain). Legacy `cli` selectors map automatically to `google`.
- **Custom Gemini API Providers & Tier-3 CtrlXVault**: Supports multiple custom Gemini API providers (official `https://generativelanguage.googleapis.com`, custom HTTPS gateways, local loopback, optional `customModelsConfig`), preserving `adc` and migrating legacy single `agent-provider.antigravity.gemini` keys via `ctrlx vault migrate --plugin antigravity` or Settings. HTTPS API keys are protected by `CtrlXVault.app` (Data Protection Keychain + Touch ID) and injected through a loopback placeholder proxy (`GOOGLE_GEMINI_BASE_URL` + `x-goog-api-key`) so the Agent never sees plaintext keys. `customModelsConfig` is stripped from persisted Resume descriptors and rebuilt from live settings on Resume.
- **Same-root native Fork & 3-tier model customization**: Native ACP Fork supports Default (`~/.gemini`) and managed Google roots (`g1 → g1`, `g1 → Gemini API/ADC` keeping `g1`), plus 3-tier model/effort policies (`Inherit Source`, `Target Account Default`, `Custom`). Cross-account native Fork (`Default ↔ gN`, `g1 ↔ g2`) is rejected before worktree or ACP side effects with explicit guidance to use Context Fork (`--context`).
- **Offline local CLI**: `ctrlx account ... antigravity`, `ctrlx vault ... --plugin antigravity`, and `ctrlx agent run antigravity [-a <alias>] [--provider <id>] [-- <extra-args...>]` run locally without requiring the CtrlX GUI Host.

## Native boundaries

- Google sign-in/account switching and Agent Platform credentials remain owned
  by agy's native sign-in/settings UI. Managed Gemini keys and the native ADC
  selector are the additional authentication integrations. CtrlX does not impersonate an
  IDE ACP client, store credentials in plugin settings, or advertise arbitrary
  third-party endpoints. Native usage JSON supplies quota pools, not a stable
  account ID, Credits balance or first-token latency. Whole-command elapsed time
  and transcript creation times are not presented as native first-token latency.
- The CLI has no separate public plan-approval Hook. Actual command permissions
  and `ask_question` waits are supported; CtrlX does not turn every PreToolUse or
  a generated plan file into an approval request.
- agy 1.5.26 and 1.5.27 TUI/usage do not honor `ANTIGRAVITY_GEMINI_DIR` as an alternate
  profile selector in isolated verification. Automatic Fork rejects those profiles;
  extra-profile quota entries report unsupported instead of reading the default
  login. Native custom app-data/credential flows remain terminal operations.
- Arbitrary inline `--settings` overrides cannot be persisted for automatic
  recovery because they can contain credentials. The display override, managed `modelProvider: gemini` and empty native-provider selectors are safe;
  API keys never enter persisted recovery descriptors.

## Validation

The follow-up acceptance uses agy **1.5.27** and bridge **0.2.1**. Private native
fixtures verify wrapped questions, four-option command permission scopes,
next-turn hook/rule reload, inline Gemini authentication and the extra-root
limitation. Native bridge acceptance also executes the current CLI under a real
AGY tool process and verifies the returned caller PID is the actual `agy` binary.
A separately signed private Host also passed both browser engines' open/read/
fill/click/screenshot/close flows and iOS identity/inventory under that same AGY
PID. Simulator boot/screenshot and the follow-up iOS device build remain
unverified because local disk capacity was exhausted; no full paired-client or
physical-device E2E is claimed.


```sh
python3 -m unittest discover -s plugins/antigravity/tests -v
CTRLX_AGY_NATIVE_PLUGIN_MAINTENANCE=1 python3 -m unittest discover \
  -s plugins/antigravity/tests -p test_sidecar.py -v
CTRLX_ANTIGRAVITY_NATIVE_TESTS=1 python3 -m unittest discover \
  -s plugins/antigravity/tests -p test_native_bridge.py -v
./scripts/unit-tests.sh -- --no-parallel --filter 'Antigravity'
CTRLX_AGY_NATIVE_IDENTITY_TESTS=1 ./scripts/unit-tests.sh -- --no-parallel \
  --filter 'AntigravityProcessSessionReaderTests|AntigravityIdentityRecoveryTests'
CTRLX_AGY_NATIVE_FORK_TESTS=1 ./scripts/unit-tests.sh -- --no-parallel \
  --filter 'AntigravityACPLifetimeTests'
```

The opt-in native identity test uses an isolated HOME/Gemini root, a fixture-only
key and a closed loopback proxy. It seeds a local error transcript, resumes it in
an idle native TUI without installing CtrlX hooks, verifies its presence handle,
rebuilds the process and verifies the same conversation under a new PID,
then checks `/new` changes the discovered UUID while argv still names the old
conversation. It does not operate personal accounts, the installed App or HK.
The opt-in native Fork check uses another private HOME and a closed loopback
proxy, verifies the copied native database and leaves the source transcript
unchanged. Both checks disable native auto-updates.

The native plugin-maintenance test installs an old version, updates to the bundled
version, checks status and uninstalls using the real agy plugin manager in both
default and additional temporary Gemini roots. It uses a private HOME and does
not make model requests or modify the user's installed plugin.

The opt-in native test uses a private HOME/Gemini root, a fixture-only API key,
a loopback TLS proxy and a private ingress socket. It installs/uninstalls only
inside that temporary root, runs two real CLI rounds in one conversation and
checks the native failure path, recovery from an API error through a Stop-hook
continuation, two continuations with identical answers, and native `userMessage`
injection. It does not use a personal account, a live tmux
pane or the installed CtrlX application's socket. Interactive TUI onboarding,
device UI and a signed full-App handoff are separate acceptance
checks; compilation is not evidence that those UI flows ran.

The native question test on agy 1.5.25 supplies a real `ask_question` model call
through the same private proxy and checks both native tool hooks, their matching
call IDs, the question notification and its resolution. Another case reloads the
Sidecar and drops PostToolUse, then checks that the next
native model invocation still resolves the Host's questions without saved call IDs.
These checks run headlessly; interactive choice selection and system notification
banners are separate checks.

Model controls are additionally verified on **agy 1.5.24 and 1.6.0** with a private,
no-network tmux fixture: native Model/Effort changes, footer confirmation and
captured empty/draft input checks. The 1.6 fixture also enables native shared-server
and Agent View startup settings, then verifies the managed invocation overrides.
`AntigravityNativeModelTests` accepts a fixture
descriptor via `CTRLX_AGY_MODEL_PROBE` (`root`, `socket`, `executable`, `tmux`);
it requires the private `cx-agy-model-*` root and its fixture marker before input.
`CTRLX_AGY_UI_EVIDENCE` enables the raw composer capture replay. These checks do
not use a personal account or establish a signed full-App/Viewer acceptance.

Official contracts:
[CLI](https://antigravity.google/docs/cli/reference),
[hooks](https://antigravity.google/docs/hooks),
[plugins](https://antigravity.google/docs/build-plugins),
[conversations](https://antigravity.google/docs/cli/conversations).
