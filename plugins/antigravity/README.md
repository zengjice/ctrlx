# Antigravity CLI integration

CtrlX bundles `antigravity` for Google's **`agy` CLI**, not the Antigravity IDE or
Gemini CLI. The verified native version is **agy 1.5.26**; automation is admitted
for 1.5.x. Python 3.9+ is required by the hook adapter. The expanded capabilities
below require bridge **0.2.0**; reinstall it and restart `agy` at a safe task
boundary after updating the app.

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
  CtrlX plugin and restart agy to load the new hook subscriptions.
- Text Agent messages and workflows, including explicit completion and loop
  approval, with exact input and final Stop/native transcript corroboration.
- Native model discovery (`agy models`) groups its declared effort variants into
  separate Model and Effort controls. The native status line identifies both
  active choices. Switching sends `/model` with the exact native variant ID and
  waits for both fields to match; no prompt or `/effort` command is injected.
  Fixed-effort models have no Effort buttons. Model IDs, names and available
  efforts come from the native catalog.
  Existing workflow variant IDs remain valid: an omitted effort preserves the
  ID's native variant, while an explicit effort takes precedence.
- Exit and Resume / workspace recovery using `agy --conversation`, preserving
  verified model, effort, mode, agent and safety options. A custom
  `ANTIGRAVITY_GEMINI_DIR` is retained. Recovery verifies the native SQLite file
  before allowing the original process to exit.
- Per-pane YOLO mode uses the native `PreToolUse` hook decision `auto_approve`.
  The updated Host verifies the hook process, current conversation and pane, waits
  for earlier ingress updates, then reads that pane's current YOLO setting. Each
  tool call gets a fresh decision; disabling YOLO restores native policy. Explicit
  Ask/Deny and administrator rules remain enforced by agy, and `ask_question`
  keeps its native interaction. A missing/old Host or unverified identity never
  grants approval. Bridge 0.1.5 is required: update the Host, reinstall the native
  CtrlX plugin and restart agy after the current task reaches a safe boundary.
  Changing YOLO does not answer an existing permission dialog. A verified dialog
  can be answered explicitly through the remote form introduced in bridge 0.2.0.
- The installed native plugin includes CtrlX CLI, file-link, browser and iOS
  skills from the application's bundled skill source.
  Version 0.1.2 also generates an always-on `rules/AGENTS.md` from the shared
  file-links skill body, using the Host's `session-skills-root` pointer beside
  its ingress socket. The sidecar's own marketplace directory is not the shared
  skill source. Local-file and image/QR output guidance therefore loads
  without the model having to choose a skill. Temporary preview images must be
  copied into the active workspace before emitting a `repo:` reference.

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
3. Restart `agy` to load the native plugin, and submit a normal prompt to confirm
   its conversation and hook before starting an automated workflow.

For the always-on output guidance, reinstall the plugin from the updated Host,
then restart `agy`. Updating only the App does not rewrite a cached native plugin
or the instructions of a running conversation. This uses Antigravity's
[native plugin rules](https://antigravity.google/docs/build-plugins/#rules);
it does not modify workspace or global instruction files.

The CtrlX Plugin status row offers Check, Update and Uninstall, like Codex and
Claude Code. Check compares the installed native plugin with the version bundled
in the running CtrlX app; it does not check or update the agy executable. Startup
also checks enabled Antigravity configurations for an older native plugin.
Update replaces an older cached native plugin and verifies the installed version;
an equal or newer version is retained. Restart agy after updating to load the new
hooks, skills and rules. Updating CtrlX alone does not update a cached native plugin.

Install/Update/Uninstall use `agy plugin` and the native `ctrlx` plugin name. They do not
rewrite the user's hooks/settings JSON or change permission policy. Additional
configuration directories are **Gemini roots** (the value of
`ANTIGRAVITY_GEMINI_DIR`), not workspace directories.

### Diagnosing delayed state updates

Bridge 0.1.3 records content-free timing automatically. Update the Host, reinstall
the native CtrlX plugin and restart `agy` to collect the full chain; updating only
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
state. SessionStart can lack an explicit input; a deferred Stop still waits for
final native evidence. Diagnose a missing Working update using PreInvocation.

### Terminal display and manual launch

CtrlX New Agent and Resume pass `--settings '{"altScreenMode":"always"}'` so each
interactive session opens a fresh full-screen buffer and restores the shell on
exit. This is a process-local override; CtrlX does not edit the native settings
file or clear terminal history. See the native
[rendering modes](https://antigravity.google/docs/settings?tab=cli#visual-rendering-modes).

With the Antigravity plugin enabled, newly created **zsh** terminals also install
a shell-local `agy` function after user startup files, like the Codex integration.
Plain `agy`, `agy -c` and `agy --conversation …` receive the same display override.
Explicit `--settings` arguments, help/version, maintenance commands and print
mode pass through unchanged. User aliases/functions take precedence;
`command agy` and absolute executable paths bypass the function.

Update the target **Host Mac** and open a new terminal to use this integration.
Existing shells are not rewritten; other shells and custom split commands keep
their original behavior. Recovery accepts the display-only inline settings but
still refuses arbitrary inline settings or settings files that may hold secrets.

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
- Native Fork requires **agy 1.5.26+ in the 1.5 series** with ACP Fork support.
  ACP creates the child; CtrlX never copies or edits the vendor database. New
  tabs, other directories and Worktrees reuse the existing Fork destinations.
- Native questions expose single/multi-select and write-in forms (including combined multi-select/custom answers) when the exact
  current TUI question can be verified. Command/file-creation permissions expose allow-once
  and deny after the real native permission menu appears. Remote responses keep
  their request ID and recheck the native menu; explicit native Ask/Deny policies
  retain precedence over YOLO. Wrapped/unknown menus stay in the terminal.
- Recent project discovery reads the native summary database even when no CtrlX
  Hook has cached that project. Tool activity exposes bounded command/file names,
  never raw command arguments, tool output or model reasoning.
- A native summary can restore Working before model execution Hooks arrive.
  Host observations require a previously observed default configuration, the same live runtime and recorded conversation.
  Unknown/busy metadata preserves the existing state.
- Ordinary replies can recover a lost Stop from a stable latest native turn and
  a fully idle summary, after native Hook continuation decisions. Workflow success
  still requires its existing Stop/explicit completion path. Native cancellation
  additionally checks the latest TUI interruption when no Stop was emitted.

## Native boundaries

- Google sign-in/account switching and Gemini/Agent Platform credentials remain
  owned by agy's native sign-in/settings UI. CtrlX shows the native quota state and
  provides instructions; it does not impersonate an IDE ACP client, store native
  credentials in plugin settings, or advertise arbitrary third-party endpoints.
- The CLI has no separate public plan-approval Hook. Actual command permissions
  and `ask_question` waits are supported; CtrlX does not turn every PreToolUse or
  a generated plan file into an approval request.
- agy 1.5.26 TUI/usage does not honor `ANTIGRAVITY_GEMINI_DIR` as an alternate
  profile selector in isolated verification. Automatic Fork rejects those profiles;
  extra-profile quota entries report unsupported instead of reading the default
  login. Native custom app-data/credential flows remain terminal operations.
- Arbitrary inline `--settings` overrides cannot be persisted for automatic
  recovery because they can contain credentials. The display-only override is safe.

## Validation

```sh
python3 -m unittest discover -s plugins/antigravity/tests -v
CTRLX_AGY_NATIVE_PLUGIN_MAINTENANCE=1 python3 -m unittest discover \
  -s plugins/antigravity/tests -p test_sidecar.py -v
CTRLX_ANTIGRAVITY_NATIVE_TESTS=1 python3 -m unittest discover \
  -s plugins/antigravity/tests -p test_native_bridge.py -v
./scripts/unit-tests.sh -- --no-parallel --filter 'Antigravity'
```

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

Model controls are additionally verified on **agy 1.5.24** with a private,
no-network tmux fixture: native Model/Effort changes, footer confirmation and
captured empty/draft input checks. `AntigravityNativeModelTests` accepts a fixture
descriptor via `CTRLX_AGY_MODEL_PROBE` (`root`, `socket`, `executable`, `tmux`);
it requires the private `cx-agy-model-*` root and its fixture marker before input.
`CTRLX_AGY_UI_EVIDENCE` enables the raw composer capture replay. These checks do
not use a personal account or establish a signed full-App/Viewer acceptance.

Official contracts:
[CLI](https://antigravity.google/docs/cli/reference),
[hooks](https://antigravity.google/docs/hooks),
[plugins](https://antigravity.google/docs/build-plugins),
[conversations](https://antigravity.google/docs/cli/conversations).
