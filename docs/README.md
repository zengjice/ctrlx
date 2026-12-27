# Technical documentation

Start with [repository rules](../AGENTS.md), [development workflow](../CONTRIBUTING.md),
then the [current architecture](architecture.md). Read only the topics relevant
to your task; the versioned plans are not an onboarding checklist.

## Product presentation

[Product demos and recording plan](product-demo-scripts.md) lists the 66-second
walkthrough and four feature clips/GIFs in English and Chinese (published in
[README.md](../README.md) and [README_ZH.md](../README_ZH.md)), followed by
remaining shots. Orbie delegation and a completed Workflow handoff still need
recording; the Workflow preview is diagnostic only.

## Current references

| Task | Read first | Implementation entry points under `CtrlxPackage/Sources/` |
|---|---|---|
| Understand roles, modules and data flow | [Architecture](architecture.md), [services](services-reference.md) | `CtrlxServerFeature/Coordinators/AppCoordinator.swift`, `CtrlxCommon/Services/ViewerConnectionManager.swift` |
| Terminal stream, reconnect, ordering | [Streaming](streaming-architecture.md) | `CtrlxServerFeature/Services/PaneStreamManager.swift`, `CtrlxServerFeature/Services/TerminalStreamService.swift`, `CtrlxCommon/Services/ViewerConnection.swift` |
| Terminal rendering, input, sizing and gestures | [Mac sizing](swiftterm-sizing.md), [iOS viewport/input](swiftterm-ios-scrolling.md), [rendering investigations](terminal-rendering-investigation.md) | `CtrlxServerFeature/Views/InteractiveTerminalView.swift`, `CtrlxFeature/Views/LiveTerminalView.swift`; SwiftTerm pin in [Package.swift](../CtrlxPackage/Package.swift) |
| Agent lifecycle, launch, resume, Fork and Questions | [Services](services-reference.md) | `CtrlxServerFeature/Plugins/`, `CtrlxPluginProtocol/`, `ClaudeCodePluginCore/`, `CodexPluginCore/`, `AntigravityPluginCore/`, `CtrlxCommon/Models/CodexQuestionPrompt.swift` |
| Cross-Agent context handoff and incremental continuation | [Handoff contract](services-reference.md#cross-agent-context-handoff-and-incremental-continuation) | `CtrlxPluginProtocol/AgentContextHandoff.swift`, `CtrlxPluginProtocol/AgentHandoffBudget.swift`, `CtrlxServerFeature/Services/AgentHandoffService.swift`, `CtrlxCommon/Views/AgentForkPanel.swift` |
| Agent Chat (opt-in experimental dual view) and Host history index | [Chat contract](services-reference.md#agent-tab-chat-presentation-mac-host-mac-viewer-and-ios), [history design](agent-chat-history-design.md) | `CtrlxCommon/UI/AgentChatPane.swift`, `CtrlxServerFeature/Services/AgentInteraction/AgentChatHistory.swift`, `CtrlxServerFeature/Coordinators/AppCoordinator+AgentChat.swift` |
| Agent identity, runtime evidence and migration | [Identity contract](agent-identity.md), [hardening design](agent-identity-hardening-design.md) | `CtrlxNetworking/Models/AgentID.swift`, `CtrlxServerFeature/Plugins/AgentEventContext.swift` |
| Multi-account subscriptions and Tier-3 API Vault (`CtrlXVault.app`) | [Account & Vault design](agent-account-vault-design.md) | `CtrlxVaultProtocol/`, `CtrlxVaultCore/`, `CtrlxVault/`, `CodexPluginCore/`, `ClaudeCodePluginCore/`, `CtrlxCLI/Commands/AccountCommands.swift`, `VaultCommands.swift`, `AgentRunCommand.swift` |
| Traex Agent support and Codex compatibility limits | [Traex](plugins/traex.md) | `CodexPluginCore/CodexDistribution.swift`, `CodexPluginCore/TraexCLIInstaller.swift`, repository `plugin/traex/` |
| Add or change a sidecar agent | [Sidecar contract](plugins/sidecar-authoring.md), [antigravity](../plugins/antigravity/README.md), [pi](../plugins/pi/README.md), [omp](../plugins/omp/README.md), [opencode](../plugins/opencode/README.md) | `CtrlxServerFeature/Plugins/Sidecar/`; plugin implementations in repository `plugins/` |
| Worktree merge status on Mac Host/Viewer and iOS | [Services](services-reference.md#worktree-merge-status) | `CtrlxServerFeature/Services/WorktreeStatusClient.swift`, `CtrlxCommon/UI/WorktreeStatusView.swift` |
| Files, uploads, preview annotations, terminal path links, Mac local IPA installation | [Files](file-browser.md) | `CtrlxCommon/UI/WorkspaceFileBrowserView.swift`, `CtrlxCommon/Utilities/TerminalFileLink.swift`, `CtrlxServerFeature/Services/FileBrowserClient.swift`, `CtrlxServerFeature/Services/IPAInstallerClient.swift` |
| Browser tabs, Viewer control, annotations | [Browser](agent-browser.md), [engines](agent-browser-engines.md), [remaining work](agent-browser-todo.md) | `CtrlxServerFeature/Services/AgentBrowserService.swift`, `CtrlxCommon/UI/RemoteBrowserView.swift`; native runtime in repository `CtrlxPackage/AgentBrowser/` |
| Browser extensions, ZIP/CRX installation, native extension windows | [Usage and limits](agent-browser.md#browser-extensions), [design and acceptance](browser-extensions-design.md) | `CtrlxServerFeature/Services/BrowserExtensions/`, `CtrlxCommon/UI/RemoteBrowserExtensionsView.swift`; native `BrowserExtensions.inc` and `ExtensionSurface.inc` |
| iOS Simulator control, pane reuse, Viewer viewing, screenshot annotation, recording and storage | [Agent iOS design](agent-simulator-design.md), [agent operations](../plugin/ctrlx/skills/agent-ios/references/operations.md) | `CtrlxServerFeature/Services/AgentSimulatorService.swift`, `CtrlxCommon/UI/RemoteSimulatorView.swift`, `CtrlxServerFeature/Services/SimulatorCoordinator.swift`, `CtrlxCLI/Commands/SimulatorCommands.swift` |
| Layout persistence | [Layout contract](folder-layout-persistence-plan.md) | `CtrlxServerFeature/Services/LayoutPersistence/`, `CtrlxFeature/Models/IOSFileBrowserWorkspace.swift` |
| Quick actions, phrases, voice input and custom buttons | [Quick actions](terminal-quick-actions.md) | `CtrlxCommon/` shared models/UI/voice core; `CtrlxFeature/` iOS and `CtrlxServerFeature/` Mac input UI |
| Wire compatibility, pairing and encryption | [Architecture](architecture.md), [E2EE design](e2ee-encryption-plan.md), [self-hosting](self-hosting.md) | `CtrlxNetworking/Models/`, `CtrlxEncryption/`, `CtrlxExternalServerLib/` |
| Notifications and actionable replies | [Current notification delivery](services-reference.md#push-notifications), [push design/history](push-notifications-plan.md) | `CtrlxCommon/Services/`, `CtrlxFeature/Services/`, `CtrlxExternalServerLib/Services/APNsService.swift` |
| Build, test, install or publish | [Contributing](../CONTRIBUTING.md), [E2E](e2e-testing.md), [release](../RELEASE.md) | Repository `scripts/`, `Config/`, `Ctrlx.xcworkspace` |
| Relay operations | [Self-hosting](self-hosting.md), [monitoring](monitoring.md), [staging](staging-relay.md) | `CtrlxExternalServerLib/configure.swift`, repository `sbin/` |
| Client–Relay communication, traffic amplification and queueing | [Communication audit and root-cause analysis](relay-communication-audit.md) | `CtrlxCommon/Services/ViewerRelayClient.swift`, `CtrlxServerFeature/Services/ConnectedViewer.swift`, `CtrlxExternalServerLib/Routes/WebSocketController.swift` |
| CLI or common Swift patterns | [CLI setup](ctrlx-cli-api.md), [full CLI & JSON-RPC reference](../CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md), [Swift patterns](swift-patterns.md), [emoji](emoji-search.md) | `CtrlxCLI/`, `CtrlxCommon/`, `CtrlxEmoji/` |

The [five-batch CLI/plugin upgrade](v3.1.34/cli-upgrade/IMPLEMENTATION_PLAN.md)
(shipped in 3.1.35) records skills maintenance, `version`/`doctor` diagnostics,
note reminders, paired Host workspace snapshots and authenticated current-Agent
Fork/Handoff/Workflow commands; experimental Agent Chat CLI control remains deferred.

## Active product backlog

See [产品需求 TODO](product-todo.md) for detachable Mac terminal windows,
argument-aware Agent commands, Agent-side CtrlX plugin update/reinstall UX, and
file-browser playback cache cleanup. Implemented behavior and deferred acceptance
are tracked separately; release contents are recorded in [MODIFICATIONS.md](../MODIFICATIONS.md).

The [Room naming migration](room-migration-design.md) covers the product
terminology and compatibility for existing CtrlX workspaces, data and peers.

The [multi-host Rooms activity-first redesign](multi-host-rooms-redesign.md)
defines the shared cross-host activity model, iOS and macOS Rooms/sidebar
redesign (without top filter pills), cross-device `@ctrlx-pinned` persistence
and Host-side `lastUserInteractionAt` recency forwarding.

The [Apple Design cross-platform UX overhaul](apple-design-ux-overhaul-design.md)
records the v3.1.58 (`db79ef1b`) UI baseline across Mac, iOS and `CtrlxCommon`,
confirmed decisions (progressive macOS 26 / iOS 26 Liquid Glass with OS 18/15
native fallbacks, full four-stage rollout, four HIG interaction fixes and
default repo verification), explicit exclusions, the four-stage engineering
design and acceptance gates.

[Moving Agent Tabs](agent-tab-room-move-design.md) covers Mac sidebar drag and drop,
the Mac and iOS menus, same-Host movement of running Agents, resource ownership,
recovery and verification.

The [single-pane terminal-tab proposal](single-pane-terminal-tabs-design.md)
records the deferred option of one pane per Agent/Terminal tab while retaining
Mac workbench splits and detached windows. It is not implemented or scheduled;
compatibility and migration decisions remain open. Its isolated tmux check does
not establish end-to-end CtrlX migration acceptance.

The [Relay access and monthly traffic quota design](relay-access-quota-design.md)
records account authentication, shared monthly Host/Viewer traffic quotas,
manual top-ups, enforcement and recovery. Monthly resets and account-wide
sharing are confirmed requirements. The first version is implemented; the report
separates focused tests and isolated runtime evidence from remaining acceptance,
including follow-up review fixes. No production deployment has occurred.

The [Orbie global Agent design](global-agent-design.md) prioritizes finding and
continuing work, selection-based delegation and a Mac global entry point. Orbie
and Orbiters reuse ordinary tmux Agent lifecycles, New Agent and native Fork.
The [Orbie work context and delegation guide](orbie-work-context-and-delegation.md)
covers answering questions, delegating to project Agents in place or to
Orbiters, and returning verified replies to the original request.
The [Feishu Channel SDK integration](orbie-feishu-channel-design.md) connects
one authorized user to the existing Orbie conversation on a Mac Host through
a Feishu bot. It covers setup, owner binding, request tracking and the remaining
real-tenant acceptance checks.
The [lightweight Orbiter Bot design](orbiter-bot-design.md) describes
user-confirmed Bots, one-off delegation to ordinary Agents, and optional
scheduled work. It covers migration, scope and acceptance criteria.
The [mixed-reply rendering design](v3.1.0/orbie/RICH_CONTENT_RENDERING.md) records
the confirmed Mac chat scope, open-source component choices, inline HTML/JavaScript
isolation and current implementation evidence.
The [iOS Orbie implementation](v3.1.0/orbie/IOS_CHAT.md) covers per-Host entry,
shared rich replies, device-local drafts and versioned Host chat commands.
The [chat appearance and navigation](v3.1.0/orbie/CHAT_REDESIGN.md) records the
confirmed Dots-inspired Mac/iOS bubble, composer, sidebar and preview-menu design,
with validation evidence kept separate from the visual proposal.
The built-in Vocabulary Orbiter handles explicit vocabulary changes.
Background collection and Dreaming remain outside the current scope.
Stage 1 implements explicit local-Host creation, pinned delivery and verified replies;
its checklist records isolated runtime evidence and limits. Stage 2 adds explicit
New/Fork tasks, verified reports, lookup/archive and continuation after restarting
the App; [its checklist](v3.1.0/orbie/STAGE2_TODO.md) records isolated Codex/Claude
acceptance and remaining limits. Stage 3 adds the global panel and read-only saved-task
lookup with isolated Codex/Claude acceptance; [its checklist](v3.1.0/orbie/STAGE3_TODO.md)
records commands, evidence and untested physical multi-display limits.
The [stage 3-Fix checklist](v3.1.0/orbie/STAGE3_FIX_TODO.md) records the current
implementation and verification: ordinary Orbie/Orbiter messages no longer create
workflows, the independent Task model has been removed, and both conversation and
workflow execution use shared Agent interaction capabilities. Explicit recovery
can restore a closed role tab to its verified native conversation in a fresh pane;
legacy records migrate with backups and retained materials. Workflows remain
explicit orchestration for one or more Agents, with simple classification labels.
The current [Orbie management contract](services-reference.md#panel-queries-and-navigation)
adds authenticated local Agent discovery, tracked delegation, result/history reads
and Workflow definition/run controls. The built-in Vocabulary Orbiter adds fixed
collection instructions and structured inputs, tracked fresh-instance submission,
and native-success/result validation before updating personal vocabulary. These reuse the existing UI services and
require native identities, stable request IDs and revisions.
The checklist covers identity, human input, UI/query changes, data migration,
resource limits and acceptance; stages 1–3 retain their historical evidence.
The [implementation plan](v3.1.0/orbie/IMPLEMENTATION_PLAN.md) now requires
3-Fix before stages 4–6 (selection delegation, file memory and acceptance).
Those later stages remain designs; this does not establish cross-device session transfer.

The [Agent Chat history design](agent-chat-history-design.md) records the
implemented rebuildable Host SQLite index and incremental sync powering opt-in
Agent Chat on Mac and iOS (with native Codex Chat input and native question
rendering added in 3.1.37); cross-device and physical-device performance
acceptance remains open. See the [current Chat contract](services-reference.md#agent-tab-chat-presentation-mac-host-mac-viewer-and-ios).

The [Orbie and Agent Tab Chat unification design](orbie-agent-chat-unification-design.md)
documents the shared conversation UI (`ChatConversationView`, `OrbieChatShell`,
`ChatSessionAdapter`) and compatible negotiated Host operations (`ManageOrbieChat`
v1 + `.chat(...)`) across Agent Tab Chat and all four Orbie/Orbiter entry points.
Stages 0–4 are implemented in source (including legacy v1 compatibility, saved
records view, Codex native delivery, parent-bound follow-up, edit-version draft
migration and removal of the superseded legacy role views); see its verification
section for compiled/unit-tested evidence versus remaining live/physical-device checks.

The [Agent identity unification plan](v3.1.0/agent-identity/IMPLEMENTATION_PLAN.md)
has all six implementation stages landed in source and governed by the
[Identity contract](agent-identity.md); physical-device and full performance
comparisons remain tracked in [ACCEPTANCE.md](v3.1.0/agent-identity/ACCEPTANCE.md).

[Workflow scenario templates](workflow-scenario-templates-design.md) covers the
eight built-in engineering workflows, Orbie selection, human approval and
candidate verification. Users maintain project conventions independently.
See the [template optimization design](workflow-templates-optimization-design.md)
for the Wire v13 / Ledger v16 topology, explicit-step attention, pre-approval
manifest verification, metadata and Orbie ergonomics overhaul.

The [multi-agent collaboration design](multi-agent-design.md) separates fixed Agent
participants from execution steps. Ordered steps can reuse one Agent, dependencies
can wait without forwarding output, and a loop can restart at review after one-time
development. The shared Mac/iOS editor provides a development/review/repair template;
its new incremental validation is tracked separately in the implementation status.
The design also includes preset-content
nodes that join upstream outputs and forward them without an Agent, alongside manual
single-Host workflows managed from Mac Host, Mac Viewer and iOS. Users choose
existing or new Agent tabs, configure per-role instructions and attachments,
connect multiple upstream/downstream nodes, and optionally repeat bounded rounds.
The Host owns global instance identity, authorization, durable handoffs and
execution; cross-Host Relay/P2P and Agent-driven orchestration remain later stages.

Content nodes have separate incremental validation in the same report. The UI and
real-Agent evidence below describes the initial Agent-only version.

The single-Host first version is implemented and its scoped acceptance is complete;
iOS automatic speech transcription on a physical device is explicitly deferred to
the user. The
[implementation status](multi-agent-design.md#10-实现进度) separates current evidence
from historical checks. Full isolated Host tests use real Codex/Claude TUI agents
with a deterministic model provider; they cover fan-out/join, six-Agent
many-to-many execution, native completion, authorization, process replacement,
human input, Questions, restart recovery and uncertain writes without replay.
Command-boundary fault injection does not claim coverage inside a PTY syscall.

Actual Mac Host, Mac Viewer and iOS UI evidence covers configuration, new Agent
creation, previews and run controls. Mac/iOS Viewers also operate the same run:
Mac starts, iOS pauses, both retain the upstream result, and Mac continues exactly
one downstream handoff before both automatically show completion. Mac Host End
keeps the Agent alive and archives its late result; native Questions require an
answer before Continue. The restored Mac workflow window's stale readiness label
is fixed, with a signed rebuild and startup UI verification.

Media checks cover snapshot transport and explicit handoff, iOS reviewed audio
text/video frames, and Mac video sampling plus automatic Chinese speech import.
Independent real-model Codex and Claude checks read the same sampled images and
reviewed transcript; they are separate from the deterministic-provider workflow
runs. The iOS simulator provides no compatible speech-recognition format, so
its automatic transcription remains unverified; the user deferred this physical
device check on October 24. Manual transcription and the explicit
unsupported-format error have been exercised.

A real Mac Viewer Pause run exposed a lost completion during a temporary Host
process-scan timeout. The bounded verification retry passes 57 focused tests and
has a signed Mac build; actual two-Viewer, End and Questions flows pass on that
build. No new process-scan fault was injected into those UI runs. The final
current-source filtered regression reports 593 tests across 68 suites, with the
opt-in system-speech test skipped in that invocation and separately exercised on
Mac. All 23 CLI/hook/skill script tests pass. Mac signing/build and iOS Simulator
build evidence are recorded with source-impact checks. This is not an unfiltered
test-suite result or a release; Apple Intelligence device evaluations were not
run, and the installed production app was not replaced.

## Active validation plans

[iOS App Store implementation plan](app-store-implementation-plan.md) records
the privacy manifest, compliance fixes and distribution gates (Mac App Store
distribution was canceled by user decision; Mac remains independently
distributed). iOS/iPadOS is released on the US App Store, while other regions
such as Mainland China and the repository's `scripts/testflight.sh` upload gate
remain tracked under `docs/app-store/`.

[Android automation research and validation](android-artemis-validation-plan.md)
consolidates the October 14–17 AVD / ARTEMIS, camera, network, Google Play and
Podman/redroid experiments, with an October 18 summary. Start with its
[result matrix](android-artemis-validation-plan.md#当前结论总览),
[next-step recommendations](android-artemis-validation-plan.md#后续建议与验收边界)
and [evidence index](android-artemis-validation-plan.md#关键证据索引).
Basic controls pass; full Meituan login and both autonomous cart runs remain
unverified. The Google APIs AVD and redroid returned raw error `121118`; the
exact rejection rule is unknown. The redroid and Google Play environments were
removed, reclaiming about 9.6 GiB; the original Google APIs AVD, its data and
diagnostic evidence remain. Cloud-phone comparisons and a CtrlX Android backend
are proposals, not completed work. Earlier framework research is in
[the simulator research](ios-simulator-research.md#补充调研google-artemis).

Workspace recovery in 3.0.76 follows [工作现场恢复设计](workspace-recovery-design.md):
session/window/pane reconstruction, detached-window layouts, Agent resume, drafts,
Host/Viewer responsibilities and acceptance criteria. [Implementation progress](v3.0.76/IMPLEMENTATION_PLAN.md)
records completed software integration and deferred hardware acceptance.
Real reboot/login and physical display-removal acceptance are deferred by the
user's 2026-10-16 decision.
The existing folder-template persistence contract remains in the layout document above.

The [Dashboard design](dashboard-design.md) defines the Mac/iOS overview of shared
Agent account quotas, Host resources and collected usage. The first implementation
has passed focused tests, Mac/iOS Simulator builds and isolated UI acceptance.
The document records source conditions and remaining Claude subscription,
cross-physical-Host and iPhone acceptance.

## How to read status and history

- **Current references** above describe the intended present contract. Some also
  retain dated investigations or acceptance records; those apply only to their
  recorded revision and scope. A recent Git modification date does not validate
  every section of a document.
- **Historical designs:** [distributed architecture plan](distributed-architecture-plan.md)
  and [original Codex integration](codex-cli-integration-plan.md) explain decisions and migrations.
  They are not current API, deployment or file-location references. Use the
  current topic and source before implementing their old checklists.
- **Versioned work:** `v*/` holds plans, TODOs and review records, not a release
  support matrix. A directory's version does not prove that all its work shipped
  in that version. Open items remain scoped follow-ups, not implicit authorization
  to implement, deploy, install or operate a user's running sessions.
- **Active browser follow-ups:** use [the browser TODO](agent-browser-todo.md) and
  [Viewer acceptance checklist](v3.0.52/STAGE1_TODO.md). Partial implementation,
  fixture tests, real-device acceptance and published artifacts are distinct.
- **Release history:** [MODIFICATIONS.md](../MODIFICATIONS.md), Git commits/tags
  and artifact manifests identify shipped source. Private publishing credentials
  and the maintainer runbook intentionally stay outside this repository; see
  [RELEASE.md](../RELEASE.md), and stop if that environment is unavailable.

## Keeping documentation useful

Update the owning topic with behavior changes; keep this index and `AGENTS.md`
short instead of duplicating contracts. When replacing an architecture, mark the
old design as historical and link its replacement. Check referenced source paths
and commands, not just Markdown links.

For important validation, record the source commit or exact build identity,
command, platform, result and limitations in the existing topic/TODO. `/tmp` and
`.build-local` paths are optional local evidence, not durable or cross-machine
proof. Preserve a small reproducible fixture/test and a result summary; do not
commit credentials, private transcripts or bulk build logs. Historical evidence
must not be relabeled as a fresh test run.
