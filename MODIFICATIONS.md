# Modifications

- **Distribution**: CtrlX
- **Fork point**: `919c7772928531d4d0bb266bdf275691d361901e`
- **Fork date**: 2026-08-14
- **Maintainer**: ZengJice `<jicezeng@gmail.com>`
- **Upstream**: [gpambrozio/Gallager](https://github.com/gpambrozio/Gallager)
- **License**: GNU AGPL-3.0

## 3.1.71 — Scheduled automation and lower background CPU

- Schedule one-time or recurring Agent messages and Workflow runs from the UI
  and CLI, with shared timer management across Hosts.
- Reduce background CPU in history scans, terminal delivery, inactive-window
  animations and Antigravity SQLite inspection.
- Wait for Codex 0.180+ startup bootstrap before Workflow input, and defer
  terminal redraws until the pending submission has been checked.
- Confirm Antigravity 1.6 image receipts and allow idle staged-media retries.
- Give Rooms deterministic identicons across Mac and iOS.
- Preserve iOS Note selection and landscape editing, and add a sticky Alt key
  to the terminal accessory keyboard.

## 3.1.70 — Resource navigation and Workflow controls

- Group resource tabs by type across Folders and unified Rooms.
- Let built-in Workflows start with an adjusted round limit and optional
  acceptance testing, and improve stalled-run check-ins with stepped backoff.
- Improve Antigravity Workflow recovery when canceled tool steps are omitted.
- Restore iOS Room tab navigation and route notifications to the owning Room.
- Simplify Rooms and Git tabs by removing the worktree status browser.

## 3.1.69 — Workflow recovery and Folder organization

- Automatically recover Workflows after the Host restarts.
- Improve Workflow creation, recycling, forks and presets, and refine teammate
  selection and same-directory execution.
- Present working directories as Folders across Mac and iOS.
- Reduce Mac build dependencies and split shared and Host features into smaller
  modules for more focused incremental builds.

## 3.1.68 — Room workspaces and Agent interaction

- Unify the top-level Room workspace and organize working directories through
  lightweight Directories.
- Improve voice input fidelity, literal transcription and custom vocabulary.
- Expand rich chat cards into a modal and keep their inline scrollbars hidden.
- Improve account and model selection, remote Agent presence and Antigravity
  Workflow recovery.
- Open the local Orbie with the global shortcut and bundle the visual explainer
  skill for supported Agents.

## 3.1.67 — Mac sidebar layout

- Keep the Mac window at its current height when the Projects sidebar displays
  the offline banner.

## 3.1.66 — Projects and Workflows across Hosts

- Add account-scoped Projects and run Project Workflows across Hosts, with
  model choices from the Host assigned to each role.
- Improve Workflow recovery and refine the prompts used to verify incremental
  repairs.
- Pin room notes and choose how long completed rooms appear in Recent.
- Coordinate local Swift builds through a shared queue to limit concurrent
  compilation.

## 3.1.65 — More concurrent network egress streams

- Allow up to 256 concurrent egress streams per pairing and bound the number
  of in-flight connection and control messages.
- Improve tunnel recovery after disconnects and restarts, and preserve buffered
  data during connection setup and graceful close.

## 3.1.64 — Legacy pairing confirmation and Workflow recovery

- Let Mac hosts explicitly confirm eligible legacy pairings for network egress
  without pairing again.
- Retry transient tmux errors during Workflow delivery while respecting manual
  takeover.
- Keep alerts for unread replies when the Mac is locked, idle, or the relevant
  window is hidden, and mark replies read when the user returns to the pane.

## 3.1.63 — Mac network egress and faster access to everyday tools

- Add opt-in network egress between paired Macs through Relay v2, with a local
  HTTP CONNECT and SOCKS5 proxy for Surge.
- Add a Quick Fork shortcut with split placement and a progress overlay.
- Improve Antigravity Workflow recovery for network errors and preserve manual
  continuation when a retry is pending.
- Refine chat defaults, room notes, hidden-file visibility, and Quick Phrases.
- Prevent the iOS tab bar from appearing inside Agent room workspaces.

## 3.1.62 — Browser compatibility and faster Agent Fork

- Require the playback-verified H.264/AAC browser engine for Mac releases and
  improve multi-format file selection across volumes.
- Speed up source checks and Fork creation across supported Agents.
- Rank recent Workflow partners higher and improve Antigravity recovery when
  native replies omit error steps.
- Fix floating-panel layout crashes and give Orbie standard window behavior
  and shared attachment controls.

## 3.1.61 — Vault access preferences and smoother Mac workflows

- Set Remote or Touch ID access per Vault provider, with policy and sync
  commands in the CLI and access status in Mac Settings.
- Open the active Workflow from the toolbar and preselect the current Agent
  when drafting a new run.
- Fix loading in floating Workflow panels and pause polling and voice capture
  when the panel is hidden.
- Improve sidebar switching, room notes saving, and floating panel dragging.
- Keep the iOS root tab bar hidden inside an Agent room.

## 3.1.60 — Workflow capture and browser reliability

- Fix a crash when capturing multiple Workflow terminal panes in Release builds,
  and preserve pane IDs in batched tmux lookups.
- Prevent browser opens from timing out while resolving unrelated Agent sessions
  and make Antigravity daemon discovery more reliable.
- Show the shared start directory once in the Workflow directory warning.

## 3.1.59 — Interface updates and faster Agent controls

- Refresh the Mac and iOS interfaces and improve transitions, navigation, and
  terminal interactions.
- Load Workflow and Agent model catalogs faster and reduce delays in native
  model reads.
- Check Fork sources and create forks with less waiting.
- Keep Antigravity subagent starts separate from the parent session and retain
  historical Workflow Stop events.

## 3.1.58 — Workflow detail panels, faster Fork, and browser updates

- Open Mac Workflow details in a non-modal panel and keep working in the
  sidebar while inspecting a run.
- Open the Fork sheet without waiting for directory browsing and isolate
  directory requests from other Viewer operations.
- Keep remote browser updates flowing when a hidden CEF context menu would
  otherwise block them.
- Improve Antigravity Google login fallback and daemon discovery. Verify the
  conversation before renaming or sending Workflow input in Antigravity 1.6.4.

## 3.1.57 — Workflow tabs, Agent titles, and attention controls

- Open top-level Workflows tabs, draft runs with Quick Start, and select
  participating Agents from the Workflow editor.
- Sync tab titles with supported Agent sessions and keep manually renamed titles.
- Mark completed items in the app bell as read in one action. Open Mac note cards
  with a single click and keep toolbar badges inside their buttons.
- Improve Antigravity login and Workflow handoff. Preserve more paginated
  history during cross-account Codex forks and keep drafts intact when answering
  detached Codex questions.

## 3.1.56 — Workflow notifications, Room Notes, and Agent recovery

- Show unread completed Workflows in the app bell and badges. Surface
  background waits, recover stalled tasks, and allow changing the round limit
  when continuing a run.
- Give Workflow roles explicit working directories and prevent directory
  conflicts between roles.
- Keep the Room Notes grid and scroll position stable while opening and closing
  the editor. Cache thumbnails to improve list scrolling.
- Preview staged chat images and make cross-account Codex forks work with
  paginated rollouts.
- Improve Antigravity permission confirmations and Codex startup prompt handling.

## 3.1.55 — Agent accounts, cross-account forks, and Workflow recovery

- Manage Antigravity accounts and use custom providers through CtrlXVault.
  Fork supported Agent sessions across subscriptions with explicit model policies.
- Send replies to Antigravity questions with free-form input and verify that
  Antigravity received the response.
- Recover interrupted Agent and Workflow runs, retry transient disconnects, and
  start concurrent Workflow runs from the Agent's Workflow list.
- Show full Mac workbench tab titles on hover, restore Room note selection and
  copy feedback, and check Agent CLI updates against each installation's source.
- Improve photo selection and full-size previews on iOS.

## 3.1.54 — Archived Agent tabs and terminal focus fixes

- Archive eligible Agent conversations when their tabs or Rooms close. Search
  and annotate conversations, resume or fork them, and restore the original
  Room when needed.
- Support Codex CLI versions through 0.299.x and check the underlying executable
  when restoring a wrapped Codex session.
- Keep terminal and chat composer input with the visible view during focus changes.
- Require CtrlX 3.1.51 or later on both sides of a Host and Viewer connection.

## 3.1.53 — Managed Agent accounts, Room notes, and Workflow recovery

- Manage separate Codex and Claude Code subscription accounts and choose
  accounts by project. CtrlXVault uses the macOS Keychain and user presence
  to protect supported API credentials.
- Create Room notes with one click, return notes awaiting acceptance to
  active, and find pinned rooms in their own sidebar section.
- Detect stalled Workflow steps with bounded progress check-ins, route
  replies directly to the waiting Agent tab, and create Agent roles during
  a run.
- Run CLI and plugin updates in the background. Fix unexpected About CtrlX
  windows and improve large file downloads over compatible Relay connections.

## 3.1.52 — Multi-host Orbie and Workflow approvals

- Open Orbie for local and paired Hosts in one Mac panel. Choose a model and
  reasoning effort when launching supported Agents, and inspect engine
  readiness and available subscription quotas.
- Resume Workflows automatically after Agent approval closes. Built-in
  review templates keep findings tied to stable IDs and ask the user to
  resolve disputes that persist across review rounds.
- Reduce Mac main-thread work from menu bar updates, toolbar layout, and
  Room and Dashboard changes.
- Restore the correct Agent executable after an in-place update and disable
  Antigravity's feedback survey by default when launching a session.

## 3.1.51 — Expanded CLI and Workflow controls

- Use the CtrlX CLI for Agents, Workflows, Orbiters, files, and Room notes.
  Supported commands can target a paired Host. Sensitive operations require
  human confirmation according to the caller's permissions.
- Open Workflows directly from the Workbench, create a Workflow in one sheet,
  and inspect running steps and outputs from the redesigned Mac window.
- Keep Workflows active while an Agent waits for approval. Verify receipts
  and recover interrupted runs more reliably after a restart.
- Open and edit Room notes with less delay. Restore Orbiter tab titles when
  resuming a session and improve room notification sync after reconnecting.

## 3.1.50 — Agent session controls and Workflow verification

- Rename Agent sessions and switch models through verified native controls
  where supported. Local and remote controls check the intended conversation
  before each change.
- Reduce terminal input and tab-switch latency. Save Room notes in the
  background and streamline Antigravity status polling.
- Improve built-in Workflow templates, waiting-step reminders, and artifact
  verification before approval. Orbie reports retain the comparison baseline
  and prioritize the final verdict.
- Run an Orbiter on demand, inspect or clear its saved baseline, and see
  disabled Orbiters in the conversation picker.

## 3.1.49 — Orbiter bots and chat reading position

- Save recurring responsibilities as Orbiters after confirmation. Schedule
  runs and manage bots by disabling, archiving, restoring, or deleting them.
- Receive verified Workflow results in the Orbie conversation that started
  the run, including after retries.
- Reopen chats at the last reading position and preview workspace Markdown
  and Mermaid files directly in a chat.
- Sort Recent rooms by recorded user actions across devices. Passive
  terminal output leaves their order alone.
- Recover Antigravity's idle state after tool cancellation and respect
  enabled YOLO settings for native auto-review prompts.

## 3.1.48 — Multi-host Rooms and unified Orbie Chat

- Organize rooms across Hosts by activity or by Host. Room pins follow
  the room across devices.
- Use a shared conversation view for Orbie, Orbiters, and Agent Chat,
  with live and saved history, drafts, and full replies.
- Let Orbie delegate work to project Agents and review eligible results.
  Stopped reviews remain read-only when a send was not confirmed.

## 3.1.47 — Complete Agent Chat replies and Orbie resume

- Automatically load verified full replies in Agent Chat and mark them as
  read once the full text can be shown.
- Reuse text transfers for viewing and copying. Keep capacity available for
  interactive Viewer requests while full replies load.
- Confirm the managed folder when manually resuming a verified Orbie
  conversation, while preserving the checks on the folder and process.

## 3.1.46 — Feishu for Orbie and Agent Chat controls

- Connect a Feishu direct chat to Orbie on Mac. Replies keep their request
  context and show elapsed time while work runs and after it completes.
- Refine the Agent Chat composer and add native conversation navigation
  when the Codex session supports it.
- Open the Room's new tab picker with a configurable shortcut. The default
  on Mac is Command-Shift-T.
- Recover verified Antigravity 1.5 conversations after the CLI is upgraded.

## 3.1.45 — Antigravity CLI 1.6 and compact Agent Chat

- Support Resume and Fork for verified standalone Antigravity CLI 1.6
  sessions and keep support for verified 1.5 sessions.
- Keep Agent Chat drafts scrollable in compact windows and size forms so
  they leave room for conversation history.
- Mark replies as read only when the conversation history has room to display.

## 3.1.44 — Agent restart and chat recovery

- Restart and resume Agents in stopped terminal panes on tmux 3.8.
- Clear temporary Agent Chat warnings after reply verification recovers.
- Stop waiting for an unanswered Antigravity request once later input closes
  that turn. Replies stay with their original requests.

## 3.1.43 — Agent recovery and room notes

- Keep the existing terminal pane when restarting an Agent. Reject delayed
  input from the previous process after the restart.
- Verify Workflow submissions while the transcript is still growing. Recover
  pending Codex folder-trust prompts and handle Agent prompts consistently.
- Preserve Codex hook state across plugin upgrades and retain verified
  Antigravity fork history when handing off context.
- Use the same editor for room notes and allow dragging the Mac notes panel
  by its header.

## 3.1.42 — Workflow templates and approval gates

- Start Workflows from scenario templates and pause at human approval gates
  before handing work to downstream steps.
- Let Orbie choose or fork Agent conversations for an individual Workflow run.
- Improve Agent Chat quick actions and default presentation. Recover delayed
  Antigravity permission prompts and replies after follow-ups sent while busy.
- Keep long notes scrollable in iOS sheets.

## 3.1.41 — Review saved Workflow replies

- Review a saved reply from an uncertain background Workflow step and confirm
  whether to use it. Choose Continue separately to start the next step.
- Open the reply review directly when continuing a Workflow that needs
  confirmation.

## 3.1.40 — Orbie work history and Workflow retry limits

- Ask Orbie to search prior work, inspect Agent tabs and their conversations,
  and follow up on delegated work. Manage role instructions in role files.
- Resume pending Codex folder-trust prompts when the Mac Host restarts.
- Set a retry limit for each Workflow rule. Reconcile stale statuses for
  Workflows that continue in the background.
- Keep Viewer input responsive while the browser page is hidden on the Host.

## 3.1.39 — Agent tab moves and more reliable Workflows

- On Mac, drag a running Agent tab onto another Room in the sidebar on the
  same Host. The Agent keeps its session.
- Open Workflows for the Host that owns the current tab. Eligible Antigravity
  network failures can retry, and legacy Orbie recovery can resume safely.
- Open workspace file links from Antigravity terminal output.
- Start remote video previews and seek with less waiting.
- Keep English words in mixed Chinese and English voice input. Suppress
  duplicate Codex hook review prompts when resuming a managed session.

## 3.1.38 — Remote terminal switching and Workflow recovery

- Reuse recently viewed remote terminals and skip unnecessary refreshes when
  the terminal size stays the same.
- Reconcile native Agent failures before automatic recovery. Recover accepted
  Workflow results when a Stop hook is missed.
- Keep Codex YOLO replies responsive when other hooks are slow.
- Make Agent Chat resources more compact on iOS.

## 3.1.37 — Native Codex input in Agent Chat

- Send messages from Agent Chat through the native Codex runtime and answer
  supported Codex questions directly in Chat.
- Keep the conversation position stable on the first scroll in Agent Chat.
- Verify the parent Codex conversation when forking with active subagents.

## 3.1.36 — Voice input and Agent recovery

- Detect when the microphone stops delivering usable audio and show how to
  recover the voice input session.
- Deliver eligible Codex auto-approvals through native hooks. Expand Codex
  questions even when a near-limit usage warning is present.
- Verify the original Antigravity conversation after resuming from idle.
- Reorder Agent tab actions and fix an iOS room view crash.

## 3.1.35 — Agent Chat previews and expanded CLI controls

- Agent Chat is experimental and now starts disabled on each device. Enable
  **Agent Chat** in Appearance settings to use it.
- Read native replies in separate bubbles, view Codex skill cards, and open
  larger HTML previews. Images load faster and sent messages appear immediately.
- Use the CLI to manage supported agent and plugin updates, inspect Host
  diagnostics, and work with Room notes and Workflows.
- Resume Antigravity sessions after patch-version updates and keep stopped
  panes out of Agent resource routing. Set note reminder dates with **Remind on**.

## 3.1.34 — Faster Agent Chat and device reconnection

- Open and refresh long Agent Chat conversations faster using an incremental
  history index on the Host. Load older Codex conversations with large image
  records and recognize completed replies after image generation.
- Send follow-up messages while an Agent is busy. Keep waiting notices from
  appearing twice.
- Reconnect an individual paired device and recover stalled Relay handshakes
  without interrupting other connections.
- On iOS, swipe between tabs from Agent Chat.

## 3.1.33 — Partial workspace recovery

- Keep the current positions of live tmux windows during a partial recovery.
  If a saved window's index is already in use, restore it at a free index and
  save that position for the next retry.
- Clear recovery errors when the affected windows, panes and saved links have
  been verified. Keep unresolved items visible for retry.

## 3.1.32 — Agent Chat input and tmux recovery

- Agent Chat updates question and approval controls while loading history.
  Codex questions that need its native interface show **Answer in Terminal**.
- Paste images directly into Agent Chat, remove attachments from the draft,
  and send images on their own. Saved drafts retain their attachments.
- Refresh long Antigravity conversations with less work as new messages
  arrive.
- Restore split layouts and use **Fit** with tmux 3.8 workspaces. On Mac,
  switching between Terminal and Chat keeps focus in the visible pane.
- On iOS, Terminal and Chat both show workbench shortcuts, and switching
  conversations keeps the previous draft's keyboard composition separate.

## 3.1.31 — Agent Chat and Room note reminders

- Switch supported Agent panes between Terminal and Chat while keeping the
  same session. Chat shows native conversation history and the verified model
  and reasoning effort, with tools for attachments, voice and saved phrases.
  Update both the Host and Viewer to use Chat remotely.
- On Mac, right-click terminal or chat content to manage the Agent in that
  pane. Chat also supports copying the selected reply text.
- Add photos or image files to Room notes and set a reminder date. Active and
  pending notes are highlighted when due or overdue. The date is shown on the
  note card and does not send notifications.
- Hand off conversations with larger native transcripts. Automatic recovery
  waits for the restarted Agent to rediscover the original conversation.
- On iOS, voice input explains when a call or another app is using the
  microphone.

## 3.1.30 — Context Fork, Agent resume and Mac shortcuts

- Enable **Use Context Fork** to start a fresh conversation with selected
  context when forking to the same Agent type in Codex, Claude Code or
  Antigravity. The option is off by default.
- Keep the live model and reasoning effort when resuming a supported Codex or
  Claude Code session. Refresh the native conversation identity before
  renaming an Agent tab.
- On Mac, Command-N creates a Room note, Command-J toggles its notes panel,
  and Command-Shift-N opens the New Room picker. Saved custom shortcuts take
  precedence. The note editor confirms successful copies.
- Opening an Agent notification on Mac gives keyboard focus to the terminal
  that sent it. Workflow details wait for Host capabilities to arrive and
  reload after reconnecting.
- Read complete local CLI requests and verify Codex Workflow results even when
  transcript records contain large archived context.

## 3.1.29 — Orbie and Workflow login recovery

- Orbie and Orbiters show recovery progress in one chat message. After a
  recognized login failure, they reopen the original conversation and retry
  the last failed message once. New input gives control back to you.
- Workflows can recover from a recognized login failure and retry the affected
  step once per round. Completed steps keep their results and attachments.
  If login fails again, sign in and choose **Continue**.
- During automatic recovery, CtrlX can skip Codex's startup update prompt
  once so the original conversation can reopen.

## 3.1.28 — Incremental Agent handoff and text selection

- Return to a verified previous Agent conversation in its existing tab and
  hand off only the history it has not seen. Handoff budgets account for the
  target model's context window and current usage.
- Select and copy locked Workflow task text, and identify retry rules by their
  clearer titles.
- Copy text selected with the mouse in the Antigravity composer on Mac.
- Group unverified account quota entries in the workbench toolbar.
- Keep iOS terminal selections stable while output arrives or the viewport
  scrolls.

## 3.1.27 — Antigravity controls, Agent handoff and Workflow retries

- Use Antigravity's native session, model and approval controls from CtrlX.
  Fork supported native sessions, answer consecutive questions and choose the
  authentication mode for a new session. Update the CtrlX plugin and restart
  Antigravity to load the new hooks.
- Carry context into a new conversation when switching between Codex, Claude
  Code and Antigravity.
- Configure when Workflows retry automatically and limit each rule to selected
  Agent types.
- Handle browser leave-page confirmation dialogs without stalling the Agent
  that closed or navigated away from the page.

## 3.1.26 — Agent recovery and Antigravity plugin updates

- Orbie and Orbiters can resume the original Agent conversation once after a
  recognized authentication failure. The failed message stays available without
  being sent again.
- Check and update the native Antigravity plugin from Mac settings. Restart
  Antigravity after updating to load the new hooks, including the fix that
  respects each pane's Yolo Mode for tool approvals.
- Workflows keep the outer Agent bound when it launches another Agent CLI
  as a helper. Brief process detection races can retry within the existing
  verification time limit.

## 3.1.25 — Markdown in Files and image recovery

- Preview Markdown directly in Files, including static HTML tables, collapsible
  sections, diagrams and workspace images.
- Markdown previews retry images interrupted by a dropped connection or
  timeout when the same Host reconnects. The document and images that already
  loaded stay in place.

## 3.1.24 — Workflow continuation and terminal input

- Resume an interrupted Codex or Traex Workflow step from the terminal banner.
  Continue keeps the original task and can reconnect a verified turn that you
  already continued manually.
- Read up to three lines of the original task in the Workflow run list. The
  Mac Workflow popover now resizes its rows when run details finish loading.
- New Develop, review and repair workflows use shorter prompts and pass the
  Developer's output and attachments to the Reviewer after development and each repair.
- Vertical scrolling in full-screen Codex on Mac now preserves the current
  composer entry while scrolling the terminal.
- Antigravity question notifications open the native terminal. Pending question
  indicators clear when the question is resolved. Update the Host, reinstall the
  CtrlX plugin for Antigravity and restart `agy` to load the new question hooks.

## 3.1.23 — Antigravity status diagnostics

- Diagnose delayed Antigravity status updates with timing records from the native
  hook and Mac Host. To collect both sets of records, update the Host, reinstall
  the CtrlX plugin for Antigravity and restart `agy` after the current task finishes.
  [Diagnostic logs](plugins/antigravity/README.md#diagnosing-delayed-state-updates)
- Antigravity workflows wait for the matching native error record before
  reporting a failed task, including when the conversation already appears idle.

## 3.1.22 — Workflow task previews and Mac tab group navigation

- See the initial task beside the Agent names in the Workflow run list when
  connected to an updated Host. Mac Agent Workflow rows now expand to fit their
  controls.
- Browse a Mac tab group's members with its down arrow. Click the group title
  to activate the tab it names.
- Workflows can retry a confirmed Antigravity server connection failure once
  the Agent is idle again.
- On iOS, pulling down the Room Notes editor saves text and images. If saving
  fails, the editor keeps the draft open for another attempt.

## 3.1.21 — Terminal sizing, Workflow controls and Markdown previews

- Choose **Fit Screen** from the Mac terminal menu to resize the terminal
  window to the Mac viewport. Click-to-fit now works with mouse-reporting
  Agents such as Codex.
- See pending questions and unread completions on terminal tabs and Mac tab
  groups. Open the Agent's Workflow menu to pause or resume its current run,
  or view its latest result. On iOS, opening a Workflow step selects its pane.
- Preview static HTML tables, images and collapsible sections in Markdown.
  Reinstall the updated Antigravity plugin and restart `agy` to load CtrlX's
  shared file preview instructions.
- Set the default Yolo Mode for each Agent type in Mac settings. The default
  is off and applies when the Host first detects an Agent.

## 3.1.20 — Workflow editing and Room Notes navigation

- Edit available or paused Workflows directly from the Agent list.
- Use the simplified Room Notes editor controls and swipe between note cards
  on iOS.
- Keep selected terminal text available to copy on iOS while new output arrives.

## 3.1.19 — On-demand Room Notes and Agent workspace controls

- Load Room Note previews and content on demand and reuse previews across
  filters with older Hosts. Permanently delete notes after confirmation.
- Browse Workflows from Agent tab toolbars and synchronize Agent tab titles
  with native conversation titles where the runtime supports it.
- Fit the Mac terminal to the local viewport on a content click after a
  remote resize, including in detached windows.

## 3.1.18 — Workflow output, faster Room Notes and CLI controls

- View the latest output in Workflow run details. Start from a Quick start
  template aligned with the main development flow, or override tasks and roles
  when starting a run from the CLI.
- Open Room Notes directly from the toolbar and create notes from the New menu.
  Preserve images when pasting note content into Workflow steps or terminals.
- Reduce transfer and refresh work when editing remote Room Notes. Compatible
  Hosts send incremental note updates and image changes.
- Use the CLI to manage Room Notes and their status, import or export note
  images, manage Host caches, and run a Relay speed test.
- Use consistent Agent and Workflow notifications and view unified Relay
  traffic in the reorganized Mac settings.

## 3.1.17 — Room Note acceptance, Antigravity controls and Relay speed tests

- Move Room Notes between Active, Pending Acceptance and Done, with easier
  access to status controls in the notes fan.
- Run Antigravity in a full-screen terminal, discover its default CLI install,
  and choose the model and reasoning effort independently.
- Keep shared terminal layout changes ordered and responsive. Make selected Mac
  tabs easier to see and preserve application-cursor input after resume.
- Simplify Workflow step controls, allow acceptance after context compaction,
  and show participating Agents in Workflow notification subtitles.
- Measure latency, jitter, upload and download from Relay settings. Speed tests
  require a Relay that supports the new endpoint. Older Relays show an
  unsupported message. See [self-hosting](docs/self-hosting.md#connection-speed-test).

## 3.1.16 — Room Notes, appearance and remote terminal responsiveness

- Paste images inline in Room Notes and mark finished notes as Done to archive
  them. Reopen completed notes when they need more work.
- Choose a unified Mac appearance preset for the app and terminal. Click a
  collapsed tab group once to return to its most recently active tab.
- Keep remote terminal input and output responsive when the Mac Host UI stalls,
  while preserving the order of snapshots and live output.
- Show participating Agents in Workflow run lists, synchronize Workflow
  notification read state, and prevent duplicate Orbie progress cards.

## 3.1.15 — Shared Room Notes and resilient workflows

- Share Notes at the Room level across Mac and iOS, with stable identities,
  bounded transfer, conflict detection and migration from existing pane Notes.
- Render Markdown images concurrently while preserving readable content and
  rejecting stale results. Separate Viewer file requests from unrelated
  commands so they no longer compete with terminal traffic.
- Improve Workflow configuration navigation, restore run history details after
  navigating back, and add rule-based retries for incomplete runs.
- Verify Codex workspace routing before exit and resume, expose custom Provider
  models without showing an invalid default, and preserve recovery state.
- Fit detached Mac terminals when activated and apply the latest terminal,
  shortcut and product-navigation fixes.
- Validation: focused tests covering Room Notes, Viewer file queues, Markdown
  previews, Workflow editor/history/retry behavior, Codex account recovery,
  Provider models, Agent restart and detached-terminal routing passed. All
  affected Swift files passed SwiftFormat; CtrlX boundary checks and Git diff
  checks passed.
- This release builds and publishes macOS only. No local Mac installation,
  iPhone installation or Relay deployment is included.

## 3.1.14 — Role-based workflows and recovery fixes

- Recover Agent model controls after CLI upgrades. Retry failed or empty
  version probes instead of caching transient discovery failures as an
  unsupported runtime, and refresh capabilities without restarting the Agent.
- Configure Workflows by role, including selectable role-specific Agent
  bindings, template duplication and per-run assignments. Migrate saved
  configurations while preserving historical run definitions and legacy Orbie
  message identities.
- Provide the iOS share inbox during first launch and expose the privacy policy
  before pairing. Center single-line Orbie drafts in the Mac panel.
- Refresh the App Store submission status, review materials and screenshots.
- Validation: the complete serial Swift test suite passed with
  `--save-space`; the real Apple Intelligence `StopFinalityEvaluationSuite`
  was explicitly skipped because it requires a supported physical evaluation
  environment. SwiftFormat, CtrlX brand/technical boundary checks, Python
  packaging/workspace tests, documentation checks and Git diff checks passed.
- This release builds and publishes macOS only. No local Mac installation,
  iPhone installation or Relay deployment is included.

## 3.1.13 — Fork settings, tab groups and terminal streaming

- Simplify Fork on Mac and iOS. Supported agents can carry over the source
  Provider and model settings when forking, including to another directory or worktree.
- Show the selected tab's title in its group on Mac and iOS. On iOS, changing
  the model or reasoning effort updates the selection and keeps the panel open.
- Batch tmux output on the Host while preserving event order, and report
  additional traffic and latency diagnostics. Compatible with Relay 3.1.12.

## 3.1.12 — Rooms, bounded Relay transport and review access

- Rename workspace containers to Rooms across Mac, iOS and the CLI, preserving
  stored identities, wire fields and legacy CLI aliases. Show progress on
  collapsed tab groups.
- Negotiate bounded encrypted transport with forwarding acknowledgements,
  shared-account scheduling, conditional previews/state/reads and pipelined
  file downloads. Keep older peers on the legacy path and preserve account
  metering. Upgrade the Relay before clients; delayed acknowledgements no
  longer make Host browser audio wait batch by batch.
- Add account-authenticated, one-use review invitations with a 30-day
  redemption deadline, restart recovery and revocation. Pairing lasts until
  explicitly removed; invitation redemption rejects remote cleartext URLs.
- Add offline bilingual privacy policies and the published policy entry,
  plus explicit provider-specific consent before cloud voice correction.
  Preserve local input when consent is declined or withdrawn.
- Prepare iOS privacy manifests and verified local Store archives/exports,
  rejecting stale source, altered bundles and recursive export paths.
  TestFlight/App Store upload remains blocked pending license and regional
  review; physical-device acceptance remains outstanding.
- Validation: 466 focused merge regressions, 47 additional tab-group
  regressions, 7 script tests, iOS device SDK builds, SwiftFormat, documentation
  links and repository boundary/diff checks passed. Native UI interaction,
  public-network audio and iPhone acceptance are not implied by these checks.
- Align legacy Viewer, file-transfer cancellation, UI teardown, model-command
  and native-plugin test fixtures with the current contracts. The release
  sweep found these stale expectations; 117 focused follow-up tests passed.
  Native lifecycle fixtures disable shutdown history writes, and editor tests
  reopen the saved configuration instead of reusing a dismissed editor.
  The real Apple Intelligence evaluation is excluded at the maintainer's
  request and is not recorded as validated.

## 3.1.11 — Global attention and Agent read synchronization

- Add a shared Needs Attention model and a unified Mac status button for local
  and remote Agent and Workflow attention. Show the Host, session and tab
  involved, open a single target directly and fall back to a grouped list.
- Keep Host-owned Orbie and Orbiter sessions below normal sessions across Mac
  and iOS, including renamed sessions and sessions retaining only resource tabs.
  Mark the latest verified reply as read when its foreground chat is viewed,
  while preserving pending approvals and questions, history and background
  reads, and compatibility with older Hosts.
- Fix Workflow editor participant controls so adding or rebinding an existing
  Agent stays scoped to the selected step. Improve tab selection, progress and
  close alignment, and expose ungrouping as a direct tab-group action.
- Add persistent per-account Relay bandwidth limits, defaulting new and existing
  accounts to a shared 2.5 Mbps without changing credentials, pairing or usage.
  Decouple cancellable bandwidth admission from APNs network timeouts while
  retaining bounded ordered delivery per device.
- Validation: 45 focused tests across 8 suites passed serially, covering Orbie
  placement and ordering, verified reply acknowledgements, attention and tab
  controls, Workflow editor behavior, Relay bandwidth migration and limiting,
  APNs queues and Viewer reconnect routing. CtrlX brand and technical boundary
  checks, SwiftFormat lint for all 75 changed Swift files, and Git diff checks
  passed.
- This release builds and publishes macOS only. No local Mac installation,
  iPhone installation or Relay deployment is included.

## 3.1.10 — Native Agent integrations and unified Orbie

- Add native pi, OpenCode and Google Antigravity support for Workflows, tracked
  messages, Fork, Resume, model controls and workspace recovery.
- Unify ongoing Orbie and Orbiter conversations in the Mac floating window,
  including paginated history, notification navigation and one Host-owned tmux
  session while preserving existing panes and conversations.
- Add configurable Mac keyboard shortcuts with conflict detection, clearing and
  default restoration. Align tab actions across Mac and iOS and add Workflow
  image previews plus explicit per-step initial-task content controls.
- Allow workspace file links to open external build artifacts while retaining
  containment for previewable documents, images and traversal.
- Prevent updater `TMPDIR` leaks and stale staging roots, and expand the public
  product guide and production demo scripts.
- Validation: targeted Agent Workflow and coordinated file-upload regressions
  passed in isolated reruns (8 parameterized cases). SwiftFormat, Markdown links,
  CtrlX brand/technical boundary and Git diff checks passed.
- This release builds and publishes macOS only. No local Mac installation,
  iPhone installation or Relay deployment is included.

## 3.1.9 — Orbie redesign and Workflow maps

- Redesign Orbie chat across macOS and iOS with a shared warm-copper message
  style, collapsible conversation navigation, compact composer controls and
  consistent rich-content actions. Preserve separate drafts, undo state,
  history paging and model-switch safeguards across full chat, quick panel,
  management and remote Viewer surfaces.
- Add Workflow step reordering with dependency-aware editing, plus visual maps
  for agent and content steps, branches, loops, connections and runtime status.
  Surface the same map in configuration, execution and run history.
- Validation: focused Orbie, Orbiter, rich-chat, Agent model and Workflow
  regression suites passed (647 tests across 62 suites). SwiftFormat, JavaScript
  syntax, CtrlX boundary and Git diff checks passed.
- This release builds and publishes macOS only. No local Mac installation,
  iPhone installation or Relay deployment is included.

## 3.1.8 — Personal vocabulary voice input

- Connect personal vocabulary to voice input so dictated text uses the user's
  terms. Each recording captures a stable vocabulary snapshot; changes made
  during recording apply to the next recording.
- Add a built-in Vocabulary Orbiter for collecting and managing personal terms.
- Stabilize iOS remote-browser keyboard input, including composition and active
  typing state during remote interaction.
- Keep stale Agent catalog state from blocking Workflow creation and execution.
- Fix macOS personal-vocabulary persistence after writes by applying iOS file
  protection only on iOS.
- Validation: targeted personal-vocabulary, voice-input, Agent/Workflow,
  remote-browser keyboard, Orbie and related regression suites passed serially.
  SwiftFormat, CtrlX boundary checks and Git diff checks passed.
- This release builds and publishes macOS only. No local Mac installation,
  iPhone installation or Relay deployment is included.

## 3.1.7 — Refreshed macOS distribution

- Rebuild the macOS distribution with the current Developer ID signing,
  notarization and Qcloud installer pipeline.
- No functional source changes since 3.1.6; the release refreshes the signed
  application package and public installer content.
- This release builds macOS only. No iPhone installation or Relay deployment is
  included.

## 3.1.6 — Orbie management and workflow run details

- Let Orbie discover and associate Agents, create Orbiters, send tracked
  messages, read receipts and history, restore native conversations, and manage
  Workflow definitions and runs through authenticated Host services.
- Add a Mac remote Orbie chat for paired Hosts, preserve Host identity and
  drafts, route local and remote notifications to the correct chat, and keep
  workspace HTML resources available in previews and generated pages.
- Keep iOS Orbie history loaded during pull-to-refresh, preserve the reader's
  position as older replies and images arrive, and ignore stale pagination
  responses after sends or page resets.
- Show each Workflow run's initial task and attachments, and clear unanswered
  Codex and Traex questions when their owning native turn completes, fails or
  aborts without clearing unrelated or reused turn state.
- Validation: targeted Orbie, Workflow, notification, Codex turn, CLI socket and
  rich-content regression suites passed serially. SwiftFormat, CtrlX boundary
  checks and Git diff checks passed.
- This release builds macOS only and publishes it with Developer ID signing and
  notarization. No iPhone installation is included.

## 3.1.5 — iOS Orbie chat and cache controls

- Add native iOS Orbie and Orbiter chat with history paging, local drafts,
  create/enable/resume flows, model settings, send/stop controls and terminal
  entry.
- Share rich chat rendering across Mac and iOS, including bounded repository
  files, images, Markdown, SVG, Mermaid and sandboxed interactive HTML.
- Bind chat commands to the paired Host and current conversation, preserve
  drafts independently from Mac, and use stable message IDs to avoid duplicate
  sends after uncertain network results.
- Add a macOS Settings page that reports file and network cache usage, exposes
  the download-cache location, cleans expired copies and clears the shared URL
  cache without touching active downloads or previews.
- Validation: targeted Orbie, RichChat, cache, file-browser and Settings
  regression suites passed serially. SwiftFormat, CtrlX boundary checks and Git
  diff checks passed.
- The formal release publishes macOS with Developer ID signing and notarization.
  The same version is then built for Ad Hoc distribution and installed on iPhone.

## 3.1.4 — Stable terminal scrolling and focused iOS sessions

- Preserve terminal screen modes when selected Pane content scrolls, keeping the
  merged tmux stream and bootstrap snapshot consistent.
- Hide completed and ended Workflow history from iOS Session rows while keeping
  active Workflows and unanswered questions visible.
- Validation: targeted regression tests passed serially (153 tests across 34
  suites). SwiftFormat, CtrlX boundary checks, and Git diff checks passed.
- The formal release publishes macOS with Developer ID signing and notarization.
  The same version is then built for Ad Hoc distribution and installed on iPhone.

## 3.1.3 — Agent notes, provider recovery and richer Orbie

- Add per-Agent notes on Mac, with an editor whose color matches the Agent card.
- Keep the default Codex provider first without duplicate choices, and persist the
  selected provider so restored native sessions resume with the correct profile.
- Preserve the correct source Tab when using Quick Fork.
- Render repository images and HTML previews in Orbie, defer diagram loading, and
  cache chat assets for faster reuse.
- Add commit and merge actions to the Workflow review template.
- Merge the `bugfix` and `orbie` branches into `main`.
- Validation: targeted regression suites passed serially (307 tests across 29
  suites). SwiftFormat, CtrlX boundary checks, and Git diff checks passed.
- This release builds macOS only. The final artifact is produced by the formal
  Developer ID signed and notarized release workflow.

## 3.1.2 — Workflow polish and iOS tab groups

- Acknowledge explicit completion calls for steps configured to finish when the
  Agent reply ends as informational successes without changing Workflow state;
  the Host still verifies the caller, live conversation and final reply.
- Put new Agent creation and post-creation guidance in the participating Agents
  section, and remove the duplicate refresh action from Workflow configuration.
- Make the full iOS Tabs group row expand or collapse its members, support
  long-press group dragging, and isolate “Ungroup Tabs” in a dedicated menu.
- Merge the `bugfix` branch into `main`.
- Validation: Workflow command, Workflow editor UI, Workflow finish, and iOS Tab
  group header tests passed serially.
- This release builds macOS only. The final artifact is produced by the formal
  Developer ID signed and notarized release workflow.

## 3.1.1 — Faster terminal and Agent workflows

- Open a new terminal directly below the current terminal with `Command-T`,
  preserving the active workspace and split context.
- Fork an Agent in place with `Command-F`, including native Fork context for
  Codex and Claude sessions. Probe Claude's login-shell defaults through a PTY
  so interactive shells cannot stall the Fork.
- Distinguish completed Workflows from Agents that need attention across Mac
  and iOS indicators, notifications, and Codex Question delivery.
- Merge the `bugfix` branch into `main`.
- Validation: targeted cross-platform regression suites passed in serial mode,
  including the 12 real Git/tmux Fork combinations and PTY-backed Claude login
  shell probes. SwiftFormat passed for all 73 changed Swift files; CtrlX brand
  and technical boundary checks and Git diff checks passed.
- This release builds macOS only. The final artifact is produced by the formal
  Developer ID signed and notarized release workflow.

## 3.1.0 — Rich Orbie replies and iOS selection scrolling

- Render mixed Markdown, repository references, workspace images, Mermaid, and
  sandboxed interactive HTML in the Mac Orbie panel, full Orbie conversation,
  and Orbiter conversations. Preserve interaction state, bounded image loading,
  and workspace file routing. See
  [rich content rendering](docs/v3.1.0/orbie/RICH_CONTENT_RENDERING.md).
- Keep selected text active while allowing fullscreen terminal drags to scroll
  the remote TUI on iOS; normal-buffer history scrolling remains local. See
  [iOS viewport and scrolling](docs/swiftterm-ios-scrolling.md).
- Validation: targeted regression suites covering rich chat rendering, artifact
  previews, terminal scrolling and selection routing, detached windows, Orbie
  conversations, Agent recovery, and Claude Workflow transcripts passed in
  serial mode. SwiftFormat passed for all 24 changed Swift files; CtrlX brand
  and technical boundary checks, JavaScript and shell syntax checks, and Git
  diff checks passed.
- This release builds macOS only. The iOS behavior change passed focused tests;
  physical-iPhone acceptance was not rerun for this version. The final artifact
  is produced by the formal Developer ID signed and notarized release workflow.

## 3.0.182 — Grouped tab reordering and reliable Workflow state

- Reorder linked Tab groups as complete units on Mac and iOS, including shared
  layouts and restored private workspaces, while keeping the Host's persisted Tab
  order synchronized. See [services](docs/services-reference.md).
- Persist Workflow notifications and expose the current run state after navigation
  or restart. Validate native submission boundaries against the complete Agent
  transcript before completing a Workflow, so unrelated sidechain activity or
  missing final evidence cannot advance a run. See
  [multi-agent design](docs/multi-agent-design.md).
- Keep iOS terminal text selection from triggering the Back navigation gesture
  when the drag begins inside the terminal. See
  [iOS viewport and scrolling](docs/swiftterm-ios-scrolling.md).
- Recognize repository file paths containing equals signs in terminal links.
- Merge the `bugfix` branch into `main`.
- Validation: targeted cross-platform regression suites passed in serial mode.
  SwiftFormat passed for all 80 changed Swift files; CtrlX brand-boundary,
  technical-boundary and Git diff checks passed.
- This release builds macOS only. The iOS behavior changes passed focused tests;
  a physical-iPhone acceptance pass was not rerun for this version. The final
  artifact is produced by the formal Developer ID signed and notarized release
  workflow.

## 3.0.181 — Stable workspace restoration and terminal selection

- Recover missing Workflow submission receipts from verified native transcript
  segments without resending tasks or replacing run history. Add explicit
  authorization renewal on Mac and iOS behind workflow protocol v10. See
  [multi-agent design](docs/multi-agent-design.md).
- Stabilize iOS terminal selection while mouse-mode reporting and native
  scrolling are active. Preserve the outer scroll owner through selection drags,
  keep history scrolling local, and resume live-tail following only after the
  viewport reaches the tail. See
  [iOS viewport and scrolling](docs/swiftterm-ios-scrolling.md).
- Apply queued terminal moves after workspace restoration and preserve
  folder-specific private tabs when shared layouts change. Keep terminal
  membership, selection and split widths consistent across Host/Viewer replies,
  resource transfers, partial recovery and detached windows. See
  [workspace persistence](docs/folder-layout-persistence-plan.md).
- Validation: the targeted cross-platform regression suites passed in serial
  mode. A single parallel Workflow editor UI assertion was transient; it passed
  when isolated and on the serial rerun. SwiftFormat, CtrlX brand and technical
  boundary checks passed for all 56 changed Swift files, and diff checks passed.
- This release builds macOS only. The iOS behavior changes passed focused tests;
  a physical-iPhone acceptance pass was not rerun for this release. The final
  artifact is produced by the formal Developer ID signed and notarized release
  workflow.

## 3.0.180 — Reliable Workflow recovery and Agent visibility

- Preserve Workflow submission receipts, terminal evidence and native submission
  boundaries across delayed events and Host restarts. Retain failure and
  background-work state while migrating storage to schema 11 with legacy
  recovery support. See [multi-agent design](docs/multi-agent-design.md).
- Continue Workflows after loop approval, including guarded retries around
  concurrent operator controls. Reduce Workflow configuration and Agent-check
  latency.
- Show Agent activity in Orbie conversations, distinguish Agent questions in
  session indicators, and mark iOS tab groups that need attention.
- Restore iOS Tab drag reordering and grouping, including shared iPad-window
  layouts. Open Mac Markdown editing in a separate window and keep the preview
  visible when switching documents.

- Validation: the latest Workflow change passed 514 related tests across the
  affected suites; 3 optional native tests were skipped. Eight focused Browser
  Annotation rendering and lifecycle tests passed after SwiftFormat normalized
  the merged annotation toolbar. SwiftFormat, brand-boundary,
  technical-boundary and diff checks passed. The unfiltered test run was
  attempted; Apple Intelligence evaluations require an eligible device, one
  file-upload test timed out, and the host Vision text-recognition service
  stalled during the run.
- This release builds macOS only. Full cross-platform E2E and physical-iPhone
  acceptance were not rerun. The final artifact is produced by the formal
  Developer ID signed and notarized release workflow.

## 3.0.179 — Live file previews and precise tab movement

- Refresh open file previews from the Host, including terminal-linked previews,
  while retaining an unsaved Markdown draft across refresh and reconnect. Add
  sanitized SVG previews, transparent PNG export, and inline Markdown editing
  with Host-side UTF-8, size, and concurrent-change checks. See
  [files](docs/file-browser.md).
- Align Mac and iOS tab and Quick Phrase drag previews with their final drop
  targets. Use edge drops for insertion, center drops to group tabs, and preserve
  shared layout movement between iPad windows connected to the same Host.
- Preserve Fork source context and expose the same Fork, rename, and Files actions
  from terminal content menus and tab menus. Start remote directory selection
  from the selected Agent's working directory. See
  [services](docs/services-reference.md).
- Clear a displayed Codex Working state after a failed or interrupted turn only
  when the active rollout proves the turn ended with an abort or error. Read the
  rollout backward across large attachments without changing the conversation.
  See [Codex plugins](docs/plugins/codex.md).
- Refresh the bilingual README and architecture diagram around the planned Room
  collaboration model while distinguishing available remote control from
  planned cross-Host Agent collaboration.

- Validation: 182 focused Swift tests across 15 suites passed, covering file
  previews and Markdown editing, Fork context, Codex session reconciliation,
  Quick Phrase ordering, shared tab movement and terminal input. The initial
  parallel test run reported a nonzero server-test target after all selected
  cases passed; the affected eight-suite server subset passed when rerun
  sequentially. SwiftFormat, brand-boundary and technical-boundary checks passed.
- This release builds macOS only. The full E2E suite, unfiltered unit suite,
  Apple Intelligence evaluations and a physical-iPhone acceptance pass were not
  rerun for this version. The final artifact is produced by the formal Developer
  ID signed and notarized release workflow.

## 3.0.178 — Clearer iOS Tabs and uninterrupted Codex activity

- Keep Codex's current turn state when context compaction starts a new session
  segment, so the terminal does not appear idle while the Agent is still active.
  See [Codex plugins](docs/plugins/codex.md).
- Keep the iOS Dashboard quota warning visually separate from the gauge icon,
  preserving both the connection indicator and warning at compact sizes.
- Make iOS Tabs reordering easier to follow with row separators, a projected
  insertion line and highlighted grouping targets. Preserve drag and drop
  between iPad windows connected to the same Host. See
  [terminal quick actions](docs/terminal-quick-actions.md).

- Validation: 27 focused Swift tests across `CodexTranslatorTests` and
  `IOSPaneLinkedTabsTests` passed, including post-compaction session start and
  shared tab insertion, grouping and cross-window model behavior.
- This release builds macOS only. The iOS behavior changes were not rerun as a
  physical-device acceptance pass for this version; the final artifact is
  Developer ID signed and notarized by the release workflow.

## 3.0.177 — Photo previews and reliable Agent continuity

- Add zoomable photo previews to terminal and workflow attachments on Mac and
  iOS. Browse recent photos and albums, refresh authorized assets and thumbnails,
  confirm edited photos before attaching them, and keep upload cancellation tied
  to the operation that opened the picker. The iOS attachment menu retains the
  system photo picker alongside the dedicated library view.
- Return from independent iOS Files, Browser and Simulator tabs to the terminal,
  window and pane from which they were opened. Keep source-linked resource tabs
  attached to their original pane while allowing independent tabs to remember
  the latest terminal origin. See [files](docs/file-browser.md).
- Clear a displayed Codex Working state only when the native rollout proves the
  submitted turn was interrupted or completed. Verify process runtime, active
  conversation, writer lifetime and turn identity, including large and partial
  records, so unrelated parent or subagent history cannot change the current
  pane state. See [Codex plugins](docs/plugins/codex.md).
- Refresh the bilingual README examples and architecture diagram around context
  continuity, long-running Agent work and cross-device recovery.

- Validation: 35 focused Swift tests across four suites passed, covering photo
  attachment state, independent iOS resource return navigation, and Codex/Traex
  turn reconciliation. The iOS resource-selection and shared-photo cancellation
  fixtures passed. SwiftFormat lint passed for all 23 changed Swift files; the
  CtrlX brand and technical boundary checks and diff checks passed. The optional
  native clipboard-paste probe was skipped because it requires an interactive
  clipboard session.
- This release builds macOS only. The full E2E suite, unfiltered unit suite,
  Apple Intelligence evaluations, native paste UI and physical-device interaction
  were not rerun as part of this publication.

## 3.0.176 — Reliable iOS terminal actions and scoped Fork

- Stabilize the iOS terminal viewport around the Tabs sheet. Suspend viewport
  measurement while the sheet is presented, discard stale queued measurements,
  and restore from the final layout when it closes. Keep the Needs Attention
  badge inside its button. Sources: `3ef41750`, `becd948e`.
- Make iOS More and terminal actions scrollable and bound to the pane and window
  captured when the menu opened. Add Host-advertised terminal-close support that
  revalidates the session and window before mutation, protects independently
  referenced sessions, and keeps completion state unread while the terminal is
  covered. Source: `5925fa59`.
- Require explicit Window and Branch names for Mac/iOS Agent Fork, start the Host
  directory browser at Home, and cancel outstanding photo reads with their
  operation. See [terminal actions](docs/terminal-quick-actions.md) and
  [iOS scrolling](docs/swiftterm-ios-scrolling.md).
- Validation: the focused Swift suites for Fork configuration, viewer workspace
  input, photo cancellation, close confirmation, native viewport, window tab
  actions, close commands and tmux recovery passed. Both iOS UI fixtures passed,
  as did the CtrlX brand and technical boundary checks and diff checks.
  SwiftFormat lint passed for 30 changed Swift files; the modified
  `TerminalNativeViewportTests.swift` retains its pre-existing full-file
  conditional-block indentation violation and was not reformatted into a
  600-line cosmetic diff.
- This release builds macOS only. iOS device packaging, real-iPhone interaction,
  the full E2E suite, the unfiltered unit suite and Apple Intelligence
  evaluations were not rerun.

## 3.0.175 — Session synchronization and workflow notifications

- Share session tab order and manual groups between Mac and iOS while retaining
  automatic groups, private tab placement, tmux indices and navigation behavior.
  Keep tab cycling and drag/drop ordering consistent across local and remote
  windows. Source: `44321c61`.
- Unify Orbie and Orbiter creation and labels. Keep Orbiter creation available
  during background refresh, expose model and effort controls, refresh the Codex
  conversation identity before resume, and add Command-F Fork actions for eligible
  Mac terminals. Source: `9ad2ab98`, `ef916d50`, `03557f4f`, `44321c61`.
- Enable Workflow completion notifications by default. Preserve workflow IDs in
  native completion events, defer navigation until the target pane is ready and
  keep notification delivery categories and actions consistent.
  Source: `45af6be6`.
- Route Chromium extension settings input through the authorized page and wait
  for acknowledgements, preserving the order of keyboard and background actions.
  Source: `7230fa9c`.
- Add a dedicated iOS Needs Attention menu shared with the app badge, including
  cross-Host and split-pane targets, direct navigation for one confirmed target
  and a list that does not change read state. Source: `4dd2207a`.
- Require explicit Host directories for other-directory Fork and explicit branch
  names for new worktrees, while keeping current-directory Fork unchanged.
  Source: `508bd1bd`.
- Keep the Mac awake by default while CtrlX runs, release the idle-sleep assertion
  on quit or opt-out, and preserve the previous disabled preference.
  Source: `b15dc7de`.

- Validation: 19 focused Swift test suites, 21 browser-probe Python tests,
  format lint for 91 changed Swift files, both boundary checks and 55 packaging
  and local-installer tests passed. A signed isolated CEF options probe confirmed
  real click, Select All, multiline replacement, ordered acknowledgement and
  fixture persistence; its broader run later stopped at an unrelated popup-window
  ownership focus gate. The final rebuild also passed 30 tests across four
  suites covering Fork validation, iOS attention state, notification navigation
  and sleep prevention.
- This release builds macOS only. Full E2E, the unfiltered unit suite and Apple
  Intelligence evaluations were not rerun. The native probe does not establish
  physical-device or cross-machine UI acceptance.

## 3.0.174 — Multiple models for custom Agent Providers

- Let Codex, Claude Code and Traex custom Providers store a default model plus
  additional model IDs. Existing single-model settings remain valid, while the
  Provider editor validates, trims and deduplicates the combined list. Each
  model continues to use its Provider's endpoint, credential and defaults.
  Source: `8bf493e2`.
- Generate Codex and Traex model catalogs from every configured model and use
  separate Traex Keychain accounts. New Agent and Fork open with the default
  model, while recovery rebuilds the current Provider model list. Claude Code
  exposes the same list through its native process-local `modelPicker`, without
  editing native settings or replaying unrelated inline settings.
  See [Provider services](docs/services-reference.md).

- Validation: 19 focused unit tests across four suites, two native Codex 0.170.0
  and Traex 0.213.1 catalog cases, lint for 18 Swift files, both boundary checks
  and diff checks passed. The native CLIs ran with isolated `HOME` and
  configuration directories and read both the default and secondary model IDs.
- This release builds macOS only. Full E2E, the unfiltered unit suite and Apple
  Intelligence evaluations were not rerun. Unrelated README and temporary-work
  edits are preserved.

## 3.0.173 — Shared Agent CLI version admission

- Use one version policy for built-in Agent workflow input and automatic resume,
  including the displayed support ranges. Admit stable Codex `0.160.x–0.179.x`,
  Claude Code `2.1.300–2.1.399`, and Traex `0.213.x–0.219.x`; reject malformed,
  prerelease and out-of-range versions for automatic resume. Preserve explicit
  manual resume and the existing process, conversation, hook and input checks.
  Source: `fbfbcccd`.
- Check the CLI actually selected for recovery instead of retaining an obsolete
  snapshot-version rejection. Range admission does not certify every included
  CLI release. See [version policy](docs/services-reference.md#built-in-agent-cli-version-admission)
  and [workspace recovery](docs/workspace-recovery-design.md).

- Validation: 100 focused tests across nine suites, lint for 16 Swift files,
  both boundary checks, diff checks and all 34 distributed-installer process/flow
  tests passed. Fresh standalone native Codex 0.170.0 and Claude Code 2.1.327
  fixtures passed idle, interrupted and approval-waiting resume, six scenarios
  total, using private tmux/configuration roots and loopback model replies.
  Original native histories were retained, no new model requests were sent on
  resume, and pending approval commands were not executed.
- This release builds macOS only. Native fixtures do not establish installed-App
  or real-account acceptance, nor compatibility with every admitted version.
  Full E2E, the unfiltered unit suite and Apple Intelligence evaluations were not
  rerun. Unrelated README and temporary-work edits are preserved.

## 3.0.172 — Serialize Orbie actions with background refresh

- Keep background inspection separate from user-operation busy state. Explicit
  reset, recovery, send and history actions reserve their operation, wait for an
  existing refresh, then read the current binding. Polling cannot overtake them
  or write an old binding back after reset. Cancellation preserves the binding,
  and deferred draft saves retain the latest input. Source: `d2bdccac`.
- Retain recovery/closed state while asynchronous checks run and publish the
  replacement only after success. Clear transient refresh errors after a healthy
  scan while preserving user-operation errors until an explicit operation or
  verified recovery succeeds. Recheck recovery availability after waiting to
  avoid launching an already-restored Agent again.
- Reset detaches only the role association, retaining the original Agent,
  messages, draft and files. Missing native conversation IDs are not inferred
  from directories or recency. See [Orbie services](docs/services-reference.md).

- Validation: 68 focused tests across 17 suites passed serially, including slow
  and failed refreshes, stale-binding protection, cancellation, recovery
  deduplication, pending-human input, error retention, history and offscreen
  native UI. All 34 distributed-installer process/flow checks, lint for three
  Swift files, both boundary checks and diff checks passed. This release builds
  macOS only; installed-App interaction, real-account CLI acceptance, full E2E,
  the unfiltered suite and Apple Intelligence evaluations were not rerun.

## 3.0.171 — Traex integration and reliable Agent workflows

- Add Traex as an independent built-in Agent, including its native plugins,
  configuration/history isolation, New Agent, Resume/Fork, questions, workflow
  messages, image targets and verified Browser/Simulator ownership. Automatic
  input admission is limited to the locally verified Traex 0.213.1; use its
  native model and hook menus. CtrlX does not import Codex accounts or Provider
  defaults into Traex. See [Traex integration](docs/plugins/traex.md).
  Source: `76149102`.
- Preserve Workflow handoffs when an Agent changes native conversations and
  recover already-completed results after Host restart without repeating input.
  Resume reply observation from durable evidence while retaining pending-hook
  guards. Sources: `a67fc397`, `f4c0a06b`, `8538af6e`.
- Show Workflow run statuses and local-Host entries consistently. Limit step
  selection to participating Agents and show cwd/pane identity when associating
  existing Agents. Sources: `aa78ae8f`, `feef9652`, `56312505`.
- Refresh Codex's native model catalog after an explicit stale-model rejection,
  then retry the requested switch once only after the target appears. Preserve
  plugin-installation diagnostics; timeouts and malformed responses cannot look
  installed merely because configuration entries remain. Sources: `ff4e3317`,
  `83f75126`.
- Include the Orbie quick-panel and delayed-recovery changes described under
  3.0.170 below. That version was prepared locally but not promoted to the public
  channel; this release replaces public 3.0.169.

- Validation: source-scoped Swift runs reported 989 tests across 125 suites
  passing after repairing the Codex installer regressions. Fresh native Traex
  plugin installation/readback/reinstallation/uninstallation and Resume argv
  checks passed in private homes. A separate real Codex 0.169.0 model-refresh
  test passed against a loopback catalog without sending model prompts or
  changing user configuration. All 24 plugin/skill checks, 34 distributed-installer
  process/flow checks, lint for 109 Swift files, both boundary checks and diff
  checks passed. Opt-in fixtures not supplied remain skipped.
- This publication builds macOS only. Fresh signed-App Traex TUI, real-account
  Fork, remote Mac/iPhone UI, full E2E, the unfiltered unit suite and Apple
  Intelligence evaluations were not run. Unrelated README and temporary-work
  edits are preserved.

## 3.0.170 — Orbie quick conversation panel

- Keep the latest three exchanges above one native composer in the global Mac
  panel. Switch between Orbie and associated Orbiters, open the Agent terminal or
  full history, and access creation/Fork through the existing forms. Drafts and
  undo history stay separate for each Agent; Return sends, Shift-Return inserts a
  line, and IME composition keeps its own Return. Source: `e1214117`.
- Distinguish delivery confirmation, work, reply verification, human input,
  uncertain results and recovery using existing evidence. Recheck never resends
  input. Show startup failures with an explicit retry that preserves an already
  running Workflow service. Keep replies visible during refresh, clear stale undo
  after draft replacement, follow new content only when reading at the bottom,
  and validate the selected Orbiter's native identity before Fork.
- Automatically finish a previously requested recovery when the original native
  conversation becomes verifiable after delayed startup, restart or a lost reply.
  Refresh does not create another terminal or resend input; a single Orbiter's
  inspection failure does not block healthy Agents. Source: `6faff356`.

- Validation: 60 focused tests in 15 suites passed serially, including isolated
  AppKit/SwiftUI controls, light/dark and narrow layouts, Agent switching, drafts,
  native undo, composition handling, scrolling, startup retry, Fork guards and
  recovery. All 34 distributed-installer process/flow checks, lint for 21 Swift
  files, both boundary checks and diff checks passed. The additional local shell
  wrapper check still fails because the user's existing wrapper drops arguments;
  it is not part of the distributed installer and was left unchanged.
- This release builds macOS only. Installed-App global hotkey/multi-display use,
  physical IME switching, real-account Fork, full E2E, the unfiltered unit suite
  and Apple Intelligence evaluations were not run. Unrelated README edits remain
  uncommitted.

## 3.0.169 — Reliable recovery of stopped Orbie Agents

- Preserve the role's last verified native conversation when an Orbie/Orbiter
  exits normally to its shell. Explicit recovery can rebuild a missing legacy
  descriptor from the exact saved conversation and verified native history;
  confirmed replacement, missing history or an unavailable plugin cannot silently
  select another conversation.
- Resume in the existing idle terminal after user confirmation, keeping its
  AgentID; restore a closed tab through the existing new-tab path. Reject busy
  or replaced terminals and preserve role drafts, message history and historical
  Workflow targets. Launch intents and pane tokens prevent duplicate starts
  after an uncertain reply.
- Settle an in-place recovery intent only after fresh workspace or role-directory
  evidence confirms the original native conversation is running. Avoid restoring
  settled intent during a concurrent request, so a subsequent normal exit can be
  resumed again. Explicit tmux guard rejection permits a fresh retry; timeouts
  and other unknown launch results retain their intent. See
  [role recovery](docs/services-reference.md#role-storage-migration-and-explicit-recovery).
  Source: `5961ca4b`.

- Validation: focused Swift suites reported 140 tests and passed serially,
  including isolated real-tmux shell respawn, persistent identity, busy-process
  and process/pane race guards, intent completion, repeat exit/resume, retained
  drafts and offscreen recovery controls/actions. Distributed-installer
  process/flow regressions passed all 34 checks. Lint for 17 Swift files, both
  boundary checks and diff checks passed.
- Fresh isolated Codex 0.169.0 and Claude Code 2.1.319 acceptance passed under
  tmux 3.6a with loopback models, including conversation continuation and closing
  private tabs before resuming the exact original native conversations. These
  checks do not replace full installed-App in-place recovery with real accounts.
  Prior codec acceptance was reused after checking the unchanged CEF framework
  hash and native engine source. Remote Mac/iPhone UI, public-provider/account
  switching, full E2E, the unfiltered unit suite and Apple Intelligence evaluations
  were not run. This release builds macOS only.

## 3.0.168 — Independent Orbie conversations and explicit Agent recovery

- Send ordinary Orbie/Orbiter messages without creating Workflow definitions,
  runs or completion instructions. Share guarded terminal input, authenticated
  native receipts and reply verification with explicit Workflows; finishing a
  Workflow leaves its Agents available for further conversation.
- Replace the standalone Orbiter Task lifecycle and two-active-task limit with
  ordinary Agent associations and a separate Workflow list. Add optional Workflow
  tags, Agent/Workflow lookup and earlier/newer/latest conversation history pages
  anchored to saved message IDs, retaining older replies and attachments.
- Add explicit Restore Original Conversation for a confirmed closed role tab.
  Resume the verified native conversation in a new tab before updating the role;
  refresh/restart never resurrects tabs or replays old messages automatically.
  Preserve pending delivery evidence and historical Workflow targets.
- Keep ordinary messaging available when Workflow storage is damaged. Preserve
  verified native failure reasons and retry temporary tmux/process scans within
  the existing verification budget, without resending input. Refresh can recheck
  uncertain receipts without creating another delivery.
- Migration backs up original role files and the Workflow ledger before converting
  verified internal records into schema-2 role associations and message history.
  Preserve native histories, material folders, attachments, user-edited definitions
  and unrelated runs. Old `orbie tasks` queries are replaced by `orbie agents`
  and `orbie workflows`; callers must use the new CLI commands. Preserve the
  pre-migration backups for rollback; replacing only the App does not restore
  the old storage format. See
  [Orbie and Orbiters](docs/services-reference.md#orbie-and-orbiters-on-the-local-mac)
  and [Stage 3-Fix](docs/v3.1.0/orbie/STAGE3_FIX_TODO.md). Source: `0f8ad28f`.

- Validation: focused Swift suites reported 393 tests and passed serially;
  34 distributed-installer process/flow regressions passed. Fresh isolated Codex
  0.169.0 and Claude Code 2.1.319 acceptance passed under tmux 3.6a with private
  loopback models, including first/follow-up messages, protected drafts/approval
  waits and closing private tabs before resuming the exact original conversations.
  No ordinary-message Workflow definitions or runs were created by the fixture.
- Lint for 60 Swift files, both boundary checks and diff checks passed. Reused
  the scoped signed-App startup/unauthorized-query smoke evidence with normal and
  damaged Workflow ledgers after source-impact review, plus prior codec acceptance
  after checking the unchanged CEF framework hash. Fresh full Close Tab/Restore UI,
  real-account/provider switching, remote Mac/iPhone UI, full E2E, the unfiltered
  unit suite and Apple Intelligence evaluations were not run. This publication
  builds macOS only and preserves unrelated working-tree README edits.

## 3.0.167 — Notification target persistence and faster voice correction

- Preserve a Viewer's authenticated stable-notification capability across Host
  restart, same-key refresh and device rename, keeping offline push targets and
  answer actions available. Clear it on key replacement, unpairing or an
  authenticated legacy Hello; late evidence for an old key cannot restore it.
  Source: `78227c4f`.
- Include iOS source that waits for a fresh target-Host workspace snapshot before
  resolving a notification, handling cold starts and reconnects without guessing
  from stale state. Distinguish connection/directory timeouts from a missing
  Agent and cancel pending navigation when superseded. This Mac publication
  does not package or install the iOS App. Source: `78227c4f`.
- Disable provider thinking for interactive voice correction and lower the
  response budget to the corrected text's needs, reducing reasoning delay while
  retaining output-completeness and literal/intent checks. Source: `aacbe5c8`.

- Validation: 109 focused Swift tests and 34 distributed-installer process/flow
  tests passed. Lint for 16 Swift files, both boundary checks and diff checks
  passed. Reused prior isolated native Orbie/Browser/Simulator acceptance after
  checking source impact, and codec acceptance after verifying the unchanged CEF
  framework hash. No fresh native UI, production APNs delivery, live-provider
  latency benchmark, physical iPhone, full E2E, unfiltered unit suite or Apple
  Intelligence evaluation was run. This release builds macOS only; its iOS
  notification navigation changes remain source-only in this publication.

## 3.0.166 — Durable Agent identity and mixed-language voice correction

- Keep Orbie, Orbiter, workflow participants and resource associations tied to
  the persistent Host/pane across process restarts and workspace moves. Preserve
  current-process, native-conversation and request checks for input, completion,
  resource authorization and notification answers; stale events cannot replace
  the current Agent. Fix participant rebinding and workflow conflict lookup.
  Sources: `db45d8c0`, `361bd2b5`.
- Restore workflow input on tmux 3.6a when paste-mode metadata is unavailable,
  retain Agent-tab navigation during inspection and remove manual Orbie reconnect.
  Source: `db45d8c0`.
- Improve Chinese/English voice correction, technical-name reconstruction and
  equivalent spoken version digits while preserving commands, literal paths and
  user intent. Give provider reasoning sufficient output budget and reject
  incomplete responses. Source: `bb28c34c`.
- Compatibility: workflow schema/wire version 8 and native-conversation cache
  schema 2 preserve backups before migration. Older workflow mutation commands
  are rejected; old Viewers retain basic navigation without precise notification
  targeting or answer actions. Rollback requires the corresponding schema backups,
  not only an older App. pi 0.1.1, omp 0.1.2 and OpenCode 0.2.3 bridge changes are
  included in source; existing installations need a plugin update and Agent
  restart/reload to obtain sequenced events. See [Agent identity](docs/agent-identity.md).

- Validation: 183 focused Swift tests passed after aligning two legacy recovery
  assertions with persistent pane identity and removing an obsolete system-unzip
  precondition; archive rejection still requires the exact zip-slip error before
  extraction. The earlier wider run's failures and interrupted broad run remain
  recorded, not counted as passing suites. pi/omp/OpenCode sidecars passed
  34/51/58 tests, and the distributed installer's 34 process/flow tests passed.
  The separate local shell-wrapper argument-forwarding test still fails and is
  outside the distributed installer. Sources: `3765601f` and the commits above.
- Fresh isolated Codex 0.169.0 and Claude Code 2.1.319 Orbie acceptance passed
  under tmux 3.6a using loopback models, including first/follow-up input guards.
  Reused the reviewed same-day signed-App Browser/Simulator resource-identity
  evidence after comparing production source, and prior codec acceptance after
  verifying the unchanged CEF framework hash/UUID. Format, boundary and diff
  checks passed. No full unfiltered suite, full E2E, physical cross-device UI,
  real-account login switching or Apple Intelligence evaluation was run for this
  publication. This release packages macOS only.

## 3.0.165 — Orbie assistant and Orbiter tasks

- Add a local Mac Orbie assistant with explicit Codex/Claude setup, a persistent
  conversation and a lightweight floating panel from the toolbar or menu bar.
  Send through the existing workflow ledger, preserve drafts on close and avoid
  creating or resending Agents during refresh or restart.
- Add Orbiter tasks using a new Agent, native Fork or explicit association.
  Preserve task/material identity across follow-ups, track verified workflow
  reports and allow up to two active task executions. Archive retains the Agent
  and history; handing a report to Orbie appends to its draft without sending.
- Add an initially unbound global shortcut, supporting a letter/digit/Space with
  any single or combined modifier. Hide the panel on Esc/focus loss, retain
  ordinary task navigation while busy and never raise it for background results.
  Add bounded saved-task lookup through the local CLI with OS-peer and native
  conversation checks; stale or same-name replacement tabs cannot inherit a task.
- Accept Claude Stop summaries that differ from their native transcript only in
  outer whitespace, retaining internal-text, turn and ancestry verification.
  See [Orbie and Orbiter](docs/services-reference.md#orbie-on-the-local-mac).
  Sources: `370ef5bf`, `13875cb3`.

- Validation: focused Swift suites reported 430 tests and passed serially;
  four AppKit panel tests also passed on rerun. Fresh isolated Codex 0.169.0 and
  Claude Code 2.1.319 Orbie conversation acceptance passed with loopback model
  fixtures. Lint for 46 Swift files, both boundary checks and diff checks passed.
- Reused evidence: earlier successful isolated signed-App task creation/Fork,
  restart, global panel focus, CLI lookup and navigation reports were preserved
  and reviewed. Fresh offscreen panel snapshots omitted SwiftUI content, so they
  are not visual acceptance; a historical visible signed-App capture was checked.
  A fresh complete stage2/3 App GUI run, real public-model behavior, physical
  multi-display/Spaces interaction, iPhone UI, full E2E and Apple Intelligence
  evaluations were not run. The opt-in two-Agent review-loop test remains skipped.
  Native browser code and codec SDK are unchanged; prior media acceptance is
  reused after checking SDK hash/UUID. This release packages macOS only.

## 3.0.164 — Continue idle workflow steps

- On an explicit user Continue, send a bounded continuation reminder to an idle
  Agent whose accepted explicit-completion step has not finished. Keep the same
  invocation and existing task, and bind the new native receipt to the current
  verified Agent/turn. Do not resend the original task or bypass drafts, questions,
  approvals, identity checks or terminal input authorization.
- Persist the attempted continuation turn before writing to the terminal, so
  repeated Continue or Host restart cannot silently duplicate an unconfirmed
  reminder. Pause with a diagnostic when continuation cannot be confirmed, while
  preserving normal scheduling and already completed results.
  See [workflow continuation](docs/multi-agent-design.md). Source: `8797f589`.

- Validation: focused Swift suites reported 316 tests and passed serially,
  covering continuation reminders, duplicate/restart protection, uncertain writes,
  current-turn receipts, failure/pause handling and workflow UI/contracts. Lint
  for seven Swift files, both boundary checks and diff checks passed. The opt-in
  real-Agent two-party workflow test was skipped; live Agent continuation, full
  E2E, iPhone UI and Apple Intelligence evaluations were not run. This release
  packages macOS only. Native browser code and codec SDK are unchanged; prior
  media acceptance is reused after checking the SDK hash/UUID.

## 3.0.163 — Agent logout/resume and workflow continuity

- Add Logout and Resume to supported Mac Agent-tab menus, confirming the account
  change before stopping the verified process. Run native logout in the same
  configuration scope before resuming the original conversation; stop if logout
  fails and reject API Provider logout before terminating its Agent.
  See [Agent restart](docs/services-reference.md). Source: `98ded85e`.
- Keep workflow scheduling tied to persistent tabs across Agent exit, login gaps
  and resume. Wait for verified recovery without replaying accepted tasks, retain
  result evidence across live-pane moves, and validate current-process receipts,
  conversation and native turns before allowing completion. Explicitly paused or
  failed runs still require Continue.
  See [workflow continuity](docs/multi-agent-design.md). Source: `99c63285`.
- Allow dragging from terminal file/web links to select text while mouse reporting
  is enabled. Double/triple clicks select words/rows; a single un-dragged click
  still opens the link. Preserve local copy behavior without forwarding partial
  mouse gestures to the Agent.
  See [terminal links](docs/file-browser.md). Source: `f5e6cf92`.
- Include source changes for stable, reordered iOS terminal action menus. This
  release packages macOS only. Source: `deae9be9`.

- Validation: focused Swift suites reported 382 tests and passed serially,
  including workflow restart/turn/result binding, native Mac link selection,
  restart/logout availability and isolation, quoted shell arguments, logout
  failure handling and legacy command compatibility. Lint for 41 Swift files,
  both boundary checks and diff checks passed. The opt-in real-Agent two-party
  workflow test was skipped; actual CLI logout/login, iPhone interaction, full
  E2E and Apple Intelligence evaluations were not run. This release packages
  macOS only. Native browser code and codec SDK are unchanged; prior media
  acceptance is reused after checking the SDK hash/UUID.

## 3.0.162 — Consolidated Relay settings and quieter Simulator actions

- Collect the Relay server URL, startup/reconnection preferences, authorization
  and traffic controls in one Mac Settings page. Keep connection status and
  pairing on Remote Access / Remote Hosts, with links to Relay. Group Agent CLI
  and CtrlX plugin versions, checks and setup together under Status.
  See [settings](docs/services-reference.md). Source: `dd763ed6`.
- Select an Agent-owned Simulator tab after open/show only when its Mac workbench
  is the key window and the same local session is still selected. Recheck after
  asynchronous device startup; background actions keep working without switching
  sessions or raising windows, including show --split.
  See [Simulator focus](docs/agent-simulator-design.md). Source: `e25b81f1`.
- Include iOS source support for receiving photos/files from system sharing,
  with an App Group inbox and separate Share extension. This Mac-only release
  does not package or install the iOS App or its new extension.
  See [system sharing](docs/file-browser.md). Source: `844780f4`.

- Validation: 65 focused Swift tests and 69 signing/package/install script
  regressions passed, including native AppKit Settings layout, Simulator focus
  protection with asynchronous startup, pairing, upload and shared-inbox storage.
  Lint for 36 Swift files, both boundary checks and diff checks passed. This
  release builds macOS only; the new iOS Share extension, physical-iPhone sharing,
  live Simulator UI, full E2E and Apple Intelligence evaluations were not run.
  Native browser code and codec SDK are unchanged; prior media acceptance is
  reused after checking the SDK hash/UUID.

## 3.0.161 — Browser shortcuts and reusable workflow presets

- Add Command-R/L/[ / ] for reload, address selection and history navigation in
  the active Mac Browser window and focused split. Host, Viewer and retained
  WebKit tabs share routing, while page control, annotation and modal guards
  remain authoritative. Outside Browser content, Command-R refreshes sessions.
  See [Browser shortcuts](docs/agent-browser.md). Source: `c305a7cf`.
- Duplicate a workflow into a new draft containing preset instructions and flow
  rules, clearing tasks, images, Agent bindings and their model settings. Add a
  toolbar Stop action using the existing end-workflow confirmation; retain Agent
  tabs, their current tasks and saved results.
  See [workflow presets](docs/multi-agent-design.md). Source: `7abbab58`.
- Resume Agents through a fresh interactive login shell, rereading the Host's
  current startup configuration before applying scoped Provider settings. Follow
  native Zsh/Bash startup rules and Bash profile precedence without modifying
  dotfiles or sourcing .bashrc a second time.
  See [Agent resume](docs/services-reference.md). Sources: `4312534c`, `49fef5b1`.

- Validation: 45 focused Swift tests passed serially, including native AppKit
  Browser shortcut/address selection and split routing, workflow duplication
  and toolbar end confirmation, and isolated Bash/Zsh startup/Agent-restart
  regressions. Lint for 19 Swift files, both boundary checks and diff checks
  passed. This release packages macOS only; full E2E, live website/paired-Viewer
  and iPhone interaction, real-model workflows and Apple Intelligence evaluations
  were not run. The native browser engine and codec SDK are unchanged; previous
  media acceptance is reused after checking the SDK hash/UUID.

## 3.0.160 — Keep running Agents available after CLI upgrades

- Let an existing workflow Agent remain eligible when its CLI version is missing
  or empty, including after an upgrade removes the original executable. Keep
  rejecting known unsupported, malformed and prerelease versions; do not replace
  a running process's version with a different CLI from PATH. Process identity,
  Hook protocol, task receipt and native-turn checks still apply. Automatic
  session-resume version checks remain independent.
  See [workflow admission](docs/multi-agent-design.md). Source: `520c9940`.

- Validation: 80 focused Swift tests passed, covering both Agent CLI ranges,
  missing/empty versions, automatic-resume separation, real fixture processes
  whose executables are removed while running, and workflow identity/Hook events.
  Lint for six Swift files, both boundary checks and diff checks passed. This
  release packages macOS only; full E2E, real-model workflows, iPhone UI and
  Apple Intelligence evaluations were not run. Browser runtime and codec SDK
  are unchanged; prior media acceptance is reused after checking SDK hash/UUID.

## 3.0.159 — Persistent file transfers and simpler Agent workflows

- Keep explicit file downloads and file/image uploads alive when switching Files
  tabs or workbenches; restore progress without duplicating the transfer. Capture
  the upload destination, retain cancellation cleanup and stop work when its tab
  closes or its connection changes. Automatic Office previews retain their
  existing cancellation behavior.
  See [file transfers](docs/file-browser.md). Sources: `ea85575c`, `aa4ee1ec`.
- Simplify workflow editing around actual Agent names, expose step deletion in
  the overview and improve repeat-start and model/effort controls. Migrate old
  role aliases using saved identities, preserve execution settings and reject
  stale configuration edits.
  See [workflow editing](docs/multi-agent-design.md). Source: `c8481e6c`.
- Use the target Provider's model, effort and shortcut defaults for Forked Agent
  tabs. Claude reads fresh-launch CLI settings with a bounded metadata-only
  probe; failed resolution stops before creating a terminal. Source-tab overrides
  are not copied, and recovery still restores its saved settings. Fork requests
  run through the background queue so model probes cannot block Viewer input.
  See [Fork defaults](docs/services-reference.md). Source: `77985aa7`.
- Route Mac Command-click file references directly to Files and Option-click to
  a new Files tab, retaining modifiers through deferred activation. Clarify the
  parent-directory navigation icon.
  Sources: `510f7c93`, `39a99fa7`.

- Validation: focused Swift suites reported 556 tests and passed with serial
  execution, covering retained file downloads/uploads, stale connection guards,
  workflow editing/migration, Fork defaults/background routing and native Mac
  terminal modifier clicks. Generated workflow UI screenshots were inspected.
  Parallel execution first produced connection/UI/video timing failures; the
  same selection passed serially without exclusions. Lint for 48 Swift files,
  both boundary checks and diff checks passed.
- Validation limits: opt-in real-Agent workflow and Files Home probes, paired
  Viewer/iPhone interaction and Apple Intelligence evaluations were not run.
  This release packages macOS only. Browser runtime and codec SDK are unchanged;
  prior native media acceptance is reused after checking the SDK hash/UUID.

## 3.0.158 — Workflow continuity and remote workspace recovery

- Bind workflows to persistent Host/window/pane identities so an Agent restart
  preserves configuration, navigation and active-run ownership. Keep an instance
  snapshot per invocation; Continue retries only explicitly failed steps and
  never replays an unconfirmed delivery. Migrate prior workflow ledgers and
  require matching management protocol versions.
  See [workflow identity](docs/multi-agent-design.md). Source: `4d93a8a9`.
- Let Mac Viewers, including detached windows, request Resume, Use Shell or Retry
  for a pending workspace pane. The Host validates its current identity and
  recovery generation before executing the existing recovery transaction;
  replaced targets and already-handled requests are rejected.
  See [workspace recovery](docs/workspace-recovery-design.md). Source: `6f716ddd`.
- Align automatic recovery with supported stable CLI ranges: Codex 0.160.x–0.169.x
  and Claude Code 2.1.300–2.1.319. Other or unknown versions retain explicit
  Resume. Use sparkles for idle session status across Apple clients.
  Sources: `32983347`, `3874c592`.

- Validation: focused Swift suites reported 486 tests and passed, including
  workflow identity/retry migration, remote recovery stale-request guards,
  CLI version ranges and native AppKit workflow editing. Six isolated native
  Codex 0.167.0 / Claude Code 2.1.319 exit-and-resume cases passed using local
  model fixtures. Lint for 55 Swift files and both boundary checks passed.
- Validation limits: an expanded plugin-core run found 20 issues in unchanged
  reinstall suites; the implementation and assertions are identical to 3.0.157,
  including old single-plugin fixtures against the existing skills/hooks split.
  These pre-existing failures remain unresolved. The opt-in real-Agent workflow
  loop, paired-Viewer interaction, iPhone UI and Apple Intelligence evaluations
  were not run. Browser runtime and codec SDK are unchanged; prior codec media
  acceptance evidence is reused after checking the SDK hash/UUID.

## 3.0.157 — Workflow steps and notification navigation

- Configure model and reasoning effort per workflow Agent step, using the
  running Agent's supported choices. Apply the selection before task delivery;
  pause without delivering the task when switching fails. Preserve selections
  in configurations and run snapshots, with protocol gating for older peers.
  See [workflow models](docs/multi-agent-design.md). Source: `9a20316b`.
- Simplify workflow editing with expandable step summaries and advanced options.
  Add steps directly from searchable Host Agents, reuse participants and connect
  new steps after all current endpoints. Preserve branching and loop settings,
  and label referenced steps with their numbers.
  Sources: `532b151c`, `b064f86a`.
- Preserve the intended Mac terminal when notification navigation races layout
  restoration. Focus the current pane owner, clear conflicting Files/Browser
  selection and cancel stale requests after manual navigation.
  See [notifications](docs/services-reference.md). Source: `3dec450c`.

- Validation: focused Swift suites reported 321 tests and passed, including
  native AppKit workflow editor interactions and notification pane selection.
  The opt-in real-Agent review-loop test was skipped. Lint for 31 changed Swift
  files, both boundary checks and diff checks passed. The codec SDK hash/UUID
  matches 3.0.156; its unchanged browser media acceptance evidence is reused.
  This release packages macOS only; physical-iPhone UI and Apple Intelligence
  evaluations were not run.

## 3.0.156 — Agent restart and browser media playback

- Add Exit and Resume to Mac Agent-tab menus for Codex and Claude Code. Resume
  the same verified conversation in the same pane with its supported original
  startup configuration, and preserve tabs during intentional exits. Delayed
  requests and SessionEnd events cannot terminate or clean up a successor.
  See [Agent restart](docs/services-reference.md). Sources: `e72d26f6`, `e57ef948`.
- Preserve remote browser audio across grouped delivery, sequence gaps and busy
  UI callbacks with bounded prebuffering and accurate rendered-frame accounting.
  See [browser audio](docs/agent-browser.md). Source: `1ddf0178`.
- Package the documented codec-enabled CEF SDK for H.264/AAC MP4 and fragmented
  Media Source playback. Verify its framework hash/UUID and run isolated native
  media acceptance before publication. This does not establish DRM or arbitrary
  website compatibility. See [inline codecs](docs/agent-browser.md). Source: `a59fa8e2`.
- Validation: 190 focused Swift tests, 57 OpenCode sidecar regressions and six
  isolated real Codex/Claude exit-and-resume cases passed, including binding,
  resource and workflow recovery checks. Lint for 48 changed Swift files and
  both boundary checks passed. This release packages macOS only; physical-iPhone
  UI and Apple Intelligence evaluations were not run.

## 3.0.155 — Retained file previews and quieter remote browsing

- Keep each Files tab's preview across tab switches and restore text/Markdown
  scrolling, PDF position and paused video time/mute after hidden-preview
  eviction. Retain at most two hidden previews, validate Host revisions on
  return and release content on close. See [file previews](docs/file-browser.md).
  Source: `d7c68355`.
- Open Markdown file and folder links on the document's source Host; preserve
  the current preview when a target is missing. Enable native text selection
  and copying in Markdown previews. Source: `d7c68355`.
- Let remote browser Viewers recover silently when navigation or resizing
  expires a captured frame. Keep the last image and control lease, discard stale
  select menus locally and preserve real transport errors until recovery.
  See [remote frames](docs/agent-browser.md). Source: `29647900`.
- Validation: all 238 focused tests passed after formatting, including native
  AppKit preview retention and playback checks. Both boundary checks and lint
  for 20 changed Swift files passed. The formal Mac package checks Developer ID
  signatures, App/DMG notarization and Gatekeeper before publication. This
  release packages macOS only; physical-iPhone UI and Apple Intelligence
  evaluations were not run.

## 3.0.154 — Mac settings and terminal menus

- Organize Mac settings by task, add searchable navigation, adaptive lists and
  a live terminal appearance preview. Keep Agent command and tmux edits in
  drafts until explicitly applied; discard unapplied edits on window close and
  confirm Provider deletion and Viewer unpairing. Application updates now live
  in About. See [settings](docs/services-reference.md). Source: `4a6f2bb3`.
- Preserve command-save and tmux validation feedback when native text fields
  commit an unchanged value; only actual edits clear that feedback.
- Add a terminal content context menu while preserving application mouse input,
  text selection and file-link actions. Bind menu actions to their captured Host
  and pane identity. See [terminal actions](docs/terminal-quick-actions.md).
- Keep the workflow close action reachable during navigation and expose pause
  and continue controls in the toolbar. Preserve the saved Git workspace when
  restoring navigation. See [workflows](docs/multi-agent-design.md).
- Validation: 88 focused Swift tests and 120 private publication/installer/COS
  regressions passed; Settings checks were rerun after the feedback fix.
  Both boundary checks and lint for 56 Swift files passed. Native Settings
  interaction acceptance runs on an isolated signed
  release candidate before publication. This release packages macOS only;
  paired-iPhone UI and Apple Intelligence evaluations were not run.

## 3.0.152 — Remote browser dropdowns and resumed workflows

- Open standard single-select dropdowns from Mac and iOS Viewers using a
  Host-backed option list. Preserve cancellation and ordinary label-link clicks;
  reject expired menus and replaced controls. Older peers keep their existing
  input path. See [remote browser controls](docs/agent-browser.md). Source: `1c75df0e`.
- Let a resumed Codex receive its first workflow task before its new process
  emits a Hook. Receipt and completion verification still require that process's
  genuine Hook evidence. See [workflow starts](docs/multi-agent-design.md).
  Source: `0e0d8b5a`.
- Include iOS source changes for exact Host/pane notification navigation,
  repeated notification taps and consistent resource-tab swipe hints and
  navigation. This release packages macOS only.
- Validation: 112 focused Swift tests, the isolated real Codex/Claude two-round
  workflow and 120 private publication/installer/COS regressions passed, along
  with both boundary checks and lint for 24 Swift files. Native dropdown
  acceptance runs on the signed release candidate before publication. Paired
  iPhone UI and Apple Intelligence evaluations were not run.

## 3.0.151 — Host file link failure diagnostics

- Include the actual absolute Host path and system reason in filesystem errors.
  File-link resolution also reports the requested relative path and captured
  Agent workspace, while retaining cancellation and existing root/containment
  checks. See [file links](docs/file-browser.md). Source: `19d56cd1`.
- Add regression coverage for opening a Git child project's report from a
  non-Git parent workspace, removed-file diagnostics and cancellation. The
  original iPhone opening failure has not been reproduced; this change improves
  diagnostics and does not establish that its cause is fixed.
- Validation: 52 focused Swift tests and 120 private publication/installer/COS
  regressions passed, alongside both boundary checks and lint for three Swift
  files. This release packages macOS only; physical-iPhone acceptance and Apple
  Intelligence evaluations were not run.

## 3.0.150 — Actionable workflow start failures

- Explain why a workflow cannot start: a missing Agent, unverifiable process or
  conversation, unsupported capabilities, busy input, drafts, pending approval
  or an unavailable prompt. Name the affected Agent and suggest the next action.
- Preserve rejected task and attachment drafts for correction and retry. Check
  readiness before per-Agent attachment limits so an unrelated attachment error
  cannot hide the actual start failure; accepted requests retain their existing
  retry and invocation safeguards. See [workflow starts](docs/multi-agent-design.md).
- Validation: all 124 focused Swift tests and 120 private publication/installer/COS
  regressions passed, along with both boundary checks and lint for seven Swift
  files. Isolated native Codex/Claude completed the two-round workflow using a
  deterministic loopback model. Paired-device UI and Apple Intelligence
  evaluations were not rerun. This release builds macOS only.

## 3.0.149 — Workflow CLI version ranges

- Admit stable Codex 0.160.x–0.169.x and Claude Code 2.1.300–2.1.319 for
  workflows, including Codex 0.167.0. Reject prerelease, malformed and out-of-range
  versions, and show the supported range in errors. Version admission remains
  separate from native Hook, conversation and process-instance validation.
  See [workflow compatibility](docs/multi-agent-design.md).
- Validation: all 111 focused Swift tests, 120 private publication/installer/COS
  regressions, both boundary checks and lint for five Swift files passed.
  Isolated Codex 0.167.0 and Claude Code 2.1.317 completed the two-round native
  workflow against a deterministic loopback model. Other admitted versions were
  checked by version-parsing tests; paired-device UI and Apple Intelligence
  evaluations were not rerun. This release builds macOS only.

## 3.0.148 — Independent Agent hooks and reliable session grouping

- Separate Codex and Claude Code skills from independently versioned lifecycle
  hook plugins. Update only missing or older components, show partial installs
  and preserve confirmed uninstall results. Publish skills at SessionStart;
  skill updates no longer require changing the hook plugin. See
  [Codex components](docs/plugins/codex.md#independent-skills-and-hook-plugins).
- Support Hook trust on tmux 3.6a and verify completed native turns before
  overriding stale Working metadata, while retaining input guards.
- Keep provisional Agent status out of Viewer snapshots and grouping until its
  tmux session is known, preventing blank session rows.
- Explain browser routing failures from detached Codex process trees. Existing
  sessions must finish and resume with `--no-daemon` in the intended pane; updating
  CtrlX cannot change a running process tree. See [routing](docs/agent-browser.md).
- Include iOS input-source changes for cursor handling, model selection styling
  and a Space button. This release packages macOS only.
- Validation: the filtered Swift run reported 85 tests with three opt-in checks
  skipped. Native plugin-manager scenarios and the two-Agent workflow passed
  separately, alongside the real Codex/tmux Hook-trust check. Workflow acceptance
  used isolated Codex 0.166.0; installed 0.167.0 remains rejected by the existing
  workflow version gate. All 120 private publication/installer/COS tests, 24 skill
  checks, both boundaries and lint for 37 Swift files passed. Paired-device UI,
  iOS target builds and Apple Intelligence evaluations were not rerun.

## 3.0.147 — User CLI setup and explicit workflow step completion

- Automatically install this user's `~/.local/bin/ctrlx` launcher and managed
  shell PATH configuration when the standard Mac App launches from Applications.
  Preserve unrelated commands and shell settings; manual uninstall disables
  automatic setup until reinstall. Open a new terminal to use the updated PATH.
  See [CLI setup](docs/ctrlx-cli-api.md).
- Let workflow steps span multiple discussion turns and advance only after
  `ctrlx workflow complete-step --invocation <ID>` when configured for explicit
  completion. Keep reply-end behavior for existing definitions and preserve
  invocation identity across pauses and restarts. See
  [step completion](docs/multi-agent-design.md#多轮讨论与步骤完成).
- Explain workflow start conflicts and preserve the rejected task/image draft
  for correction instead of losing it.
- Include iOS source changes moving Model to the input toolbar and using the
  native paste menu in workflow input. This release packages macOS only.
- Validation: the filtered run reported 326 Swift tests, with the opt-in native
  CLI case skipped there and then passed separately using private Codex/Claude
  instances and a deterministic loopback model. All 120 private publication,
  installer and COS regressions, 23 skill checks, both boundary checks and lint
  for 47 Swift files passed. Paired-device UI, live-model multi-turn discussion
  and Apple Intelligence evaluations were not rerun.

## 3.0.146 — Browser control recovery and Mac settings fixes

- Restore Viewer browser control after switching tabs by waiting for this
  connection's pending release before requesting the same page again. Report
  busy/unavailable pages accurately and record scoped rejection reasons in Debug
  Mode. See [Viewer control](docs/agent-browser.md#viewer-browser-surface).
- Show two complete vertical Agent cards in the Mac New Agent popover; scroll
  additional cards and expanded directory browsers within the list.
- Group Viewer Relay allowances by server and account, using the latest quota
  snapshot while retaining per-pair credentials and reconnect checks.
- Reject expired or abandoned installer Quit requests before shutdown begins.
  Publish the matching private installer template with this Host update; ordinary
  Quit remains supported. See [installation](RELEASE.md#publish-only-the-macos-package).
- Validation: the filtered Swift run reported 75 tests with one opt-in native
  audio-device check skipped. All 120 private publisher/installer/COS regressions,
  43 local-installer checks, both boundary checks and SwiftFormat lint for 18
  changed Swift files passed. Signed native-runtime acceptance is recorded
  separately; paired-device UI and Apple Intelligence evaluations were not rerun.


## 3.0.145 — Unified new-tab picker and official Provider defaults

- Open the same compact Mac tab picker from **+** and **⌘T**, with New Agent
  selected initially. Support arrow keys, Return and Escape while preserving
  Terminal, resource and local Git actions.
- Default Codex creation forms to OpenAI official login and Claude Code forms
  to Anthropic official login when the Host offers them. Preserve explicit
  CLI/custom choices and saved Host settings. See
  [Agent creation](docs/services-reference.md#start-an-agent-window-in-an-existing-session-mac-and-ios).
- Include iOS source changes for Model/Effort controls and resource navigation
  cues; they require a later iOS build and installation. This release packages
  macOS only. See [model controls](docs/terminal-quick-actions.md#ios-model-controls).
- Validation: all 81 focused Swift tests passed, including AppKit picker keyboard
  interaction and creation-form Provider checks. All 120 private publication,
  installer and COS regressions, both boundary checks and SwiftFormat lint for
  the 27 changed Swift files passed. Paired-device UI, iOS target validation and
  Apple Intelligence evaluations were not rerun for this Mac release.

## 3.0.144 — Workflow interaction, browser audio and recovered terminals

- Allow manual typing, pasting and answers while Agent workflows run. Pause and
  Continue control new task delivery; completion stays bound to the original
  invocation and native turn. Read growing transcripts incrementally when
  verifying completion. See [workflow behavior](docs/multi-agent-design.md).
- Buffer browser audio through brief Host stalls and grouped network delivery,
  with a 256 ms playback prebuffer and bounded queues. Longer interruptions can
  still exhaust the buffer. See [browser audio](docs/agent-browser.md#viewer-page-sound).
- Preserve Codex shell integration after a recovered Agent exits, including
  hook trust and process-local launch defaults in supported zsh terminals.
  See [Codex launches](docs/plugins/codex.md#manual-launch-in-a-ctrlx-terminal).
- Keep incremental iOS build caches by default; explicit `--save-space` remains
  available. This release packages macOS only.
- Validation: the filtered Swift run reported 376 tests with four opt-in native
  Agent/audio checks skipped. All 120 private publication/installer/COS checks,
  59 local packaging-script checks, the native audio-buffer regression and both
  repository boundary checks passed. Full real-Agent workflows, paired-device
  UI acceptance and Apple Intelligence evaluations were not rerun.

## 3.0.143 — Settings layout and process-local Codex launches

- Keep Sidebar and Editors settings inside the Mac Settings window when
  switching categories or resizing. Scroll long content without pushing the
  category navigation outside the visible window.
- Explicitly pass `--no-daemon` to CtrlX-managed interactive Codex launches,
  including manual launches in newly created zsh terminals. Preserve an explicit
  remote endpoint and omit interactive defaults for maintenance commands.
  Existing terminals and running Agents retain their current behavior; update
  the Host and create a new terminal to receive the shell integration change.
  See [Codex launch behavior](docs/plugins/codex.md#manual-launch-in-a-ctrlx-terminal).
- Validation: 319 focused Swift regressions, 120 private publication/installer/COS
  checks and both repository boundary checks passed. Reused isolated Settings
  UI acceptance after matching the reviewed source and test hashes. Long-duration
  UI testing, other Mac hardware/OS versions and Apple Intelligence evaluations
  were not rerun. This release builds macOS only.

## 3.0.142 — Relay account access and workflow controls

- Add optional Relay access keys, per-pair Host/Viewer credentials and shared
  monthly traffic allowances, with persistent accounting, administrator top-ups
  and reconnect after quota recovery. Open mode remains the default; deploy
  compatible clients before enabling `RELAY_ACCESS_MODE=metered`, then pair
  existing devices again. See [migration and operations](docs/self-hosting.md#optional-account-authentication-and-traffic-quotas).
- Preserve quota admission for queued APNs alerts and badge updates; normal
  cancellation and stale connections cannot disconnect a healthy replacement.
- Streamline workflow task/image entry and run controls, and allow replies to
  Agent Questions without pausing the workflow. Improve iOS terminal fitting
  after keyboard dismissal and attention badges.
- Validation before packaging: the merged source passed 316 focused Swift tests
  and 89 build/cleanup script tests. Native quota acceptance was opt-in and skipped
  in that run; production migration and physical-device checks are separate.

## 3.0.141 — Browser downloads and Host workflow improvements

- Save human-initiated browser downloads, including POST responses and Blob
  exports, on the source Host. Show progress on Mac Host and Mac/iOS Viewers;
  Viewers open completed files through the Host's Files tab. Agent downloads
  retain their existing authorization and 6 MiB limit. See
  [browser downloads](docs/agent-browser.md#human-downloads).
- Guide Mac Hosts through enabling Full Disk Access from first launch and
  Settings, with shortcuts to System Settings and the installed App in Finder.
  Permission remains controlled by the user in macOS.
- Sort sessions by persisted Agent task activity across restarts and Viewers,
  and suppress session-start notifications while retaining actionable events.
- Allow a fresh Codex Agent to join a workflow before its first native
  conversation record exists; bind the conversation only after an authenticated
  task receipt. Preserve process ownership and workflow history checks.
- Make iOS Simulator validation explicit and clean its compilation caches after
  successful managed checks. Mac publication builds macOS only.
- Validation: focused Swift regressions, 120 private publication/installer/COS
  checks and both repository boundary checks passed. Reused ten isolated native
  browser-download checks after verifying unchanged native sources and fixture.
  The opt-in live Agent loop, Apple Intelligence evaluations and paired-device
  UI acceptance were not rerun.

## 3.0.140 — Quick phrase synchronization after pairing

- Refresh quick phrase synchronization with the current local device identity
  after pairing, rather than retaining the identity captured before pairing.
  See [quick phrase synchronization](docs/terminal-quick-actions.md).

## 3.0.139 — Browser audio and Agent workflow reliability

- Keep remote browser audio within bounded Host/Viewer frame budgets, prebuffer
  playback and recover after underruns or sequence gaps. Delayed capture reads
  drain the native ring without changing playback speed or the Relay protocol.
- Confirm newly started Codex conversations from their first native receipts
  before binding workflow execution. Preserve invocation ownership across
  discovery and pause uncertain handoffs instead of replaying input.
- Opening an IPA on Mac no longer creates an extra workspace window.
- iOS notification source now uses APNs independently of Viewer presence and
  removes background monitoring tasks. This policy requires updated iOS and
  Relay builds; Mac-only publication does not deploy either component.
- Validation: 90 focused Swift regressions, 120 private publisher/installer/COS
  checks, the native audio ring regression and isolated signed browser audio
  acceptance passed. Apple Intelligence evaluations were not run.

## 3.0.138 — Unified iOS terminal input controls

- Keep the complete iOS terminal input toolbar at the bottom. Remove the
  Top Right layout and its setting; older position preferences no longer hide
  controls or disable tapping an empty input area to toggle the keyboard.
  All 29 focused input tests and the Release device build/signing checks pass;
  the updated toolbar still requires physical-device UI acceptance.

## 3.0.137 — Reliable iOS push token registration

- Register paired iOS devices with APNs on launch even when automatic Host
  connection is disabled. Forward tokens when the APNs callback arrives instead
  of taking a single snapshot after a fixed delay.
- Retain the latest token while a Relay connection is unavailable, send it after
  Viewer registration is acknowledged, and re-register it after reconnection.
  Debug Mode shows notification permission, token availability and registration
  errors without displaying the token itself.
- Update the existing `com.gravtice.ctrlx` iOS installation in place. Background
  delivery requires the Relay's production APNs environment and matching topic.
  Seven focused token/transport tests, the Release device build and Ad Hoc
  signing checks pass. The user confirmed a production APNs notification on the
  locked iPhone with both Viewer connections disconnected and the full encrypted
  message successfully decrypted.

## 3.0.136 — Gravtice identity migration and production iOS signing

- Move the Mac bundle ID to `com.gravtice.ctrlx.macos`. Before app services
  initialize, copy and verify the previous Keychain service into
  `com.gravtice.ctrlx.e2ee` and import the old preferences domain. Retain both
  sources; conflicts or denied Keychain access stop startup without replacing
  keys. Identical interrupted copies can resume, and completed migrations do
  not resurrect credentials subsequently deleted from the new service.
- Preserve existing Mac configuration and pairing identity during upgrades.
  Permit only the explicit old-to-new bundle transition in the local installer,
  retain rollback backups, and update CLI discovery and isolated test App IDs.
  Migration progress is available in the `identity-migration` system log.
- Move iOS and its notification extension to `com.gravtice.ctrlx` and
  `com.gravtice.ctrlx.notification-service`, with shared App/Keychain groups.
  This is a separate iOS installation: retain the old App, import ordinary
  preferences before first launch, and pair again. Relay APNs configuration
  must match the new topic and selected environment; see
  [migration requirements](RELEASE.md#gravtice-identity-transition).
- Add explicit Ad Hoc signing with Apple Distribution and production APNs.
  Before compilation, require matching unexpired profiles, registered devices,
  capabilities and a common installed signing identity. Verify final signed
  entitlements and keep Ad Hoc packages separate from development artifacts.
  TestFlight/App Store upload remains disabled.
- Validation: all 281 repository script checks, 32 focused Swift migration/update
  tests and 94 private installer/publisher tests passed. Both previously stale
  UI test fixtures compile again. Changed Swift files pass formatting checks;
  formal signing, App/DMG notarization and Gatekeeper checks remain mandatory
  release gates. iOS device builds are separate from this Mac-only publication.

## 3.0.135 — Developer ID signing and notarized Mac releases

3.0.133 and 3.0.134 remained internal candidates and were not distributed.

- Keep menu-bar attention/quota observation inside its label instead of the
  App Scene body, reducing unrelated scene updates while preserving initial
  Dock badges and updates when no Sessions window is open.

- Restore model/effort shortcuts on tmux 3.6a using a guarded single-line native
  paste when the paste-mode field is unavailable. Preserve foreground process,
  cursor, size, copy-mode, identity and human-input checks; automatic workflows
  and hook approval retain their explicit input-mode requirement. Update the
  Host to receive this compatibility fix.
- Add a formal Mac release path with Developer ID signatures, secure timestamps
  and Hardened Runtime checks for every embedded native component. Sign CEF
  libraries, helpers, the automation engine and the enclosing App in order;
  grant JIT only to Renderer/GPU helpers and preserve the customized CEF SDK.
- Require separate accepted notarizations, stapled tickets and Gatekeeper
  acceptance for the App and DMG before local package replacement or public
  installer promotion. Retain failed inputs, logs and submission IDs; resume
  notarization waits without submitting the same input again.
- Disable S3 transfer acceleration/progress callbacks for notarization uploads
  after an observed Apple notarytool upload crash, and preserve process status
  when the tool exits without diagnostics. Allow an archive-only preparation
  phase so confirmed inputs can continue from a clean release checkout.
- Build formal archives for Apple Silicon, matching the bundled CEF SDK.
  Reuse Mac compilation caches for formal archives and keep signing credentials
  in Keychain. Continue to support explicit local development packages.
- Retain the original upstream engine hash for development builds. Formally
  signed engines must carry the fixed upstream hash in their signing identifier
  and pass strict Developer ID validation against the running CLI's team.
- Make the isolated browser fixture use its own explicit API socket and wait
  for the restored page's presentation before testing restart persistence.
- Validation: 97 repository script tests, 43 CLI tests, focused workflow/model
  regressions and 118 private publisher/COS/installer
  tests passed. Native menu-bar label tests passed for local and remote state,
  including badge updates without invalidating the parent view. A Developer
  ID-signed isolated App with the updated CLI passed native page actions,
  multi-session routing, ownership checks, graceful restart, profile persistence
  and stale-grant rejection without new crash reports. Both browser engines
  passed the complete managed-engine acceptance; separate native signature
  probes accepted the pinned build and rejected tampering, unrelated identifiers
  and forged ad-hoc attestations. Full Swift and iOS
  regression were not rerun. Formal notarization
  and final package checks are enforced by the release workflow.

## 3.0.132 — Workflow input checks during terminal redraw

- Avoid pausing workflows when switching tabs briefly moves Codex's cursor
  during a terminal redraw. Recheck unrecognized input at 100 ms intervals,
  at most four times, before inspection or submission. Drafts, questions,
  copy mode, identity changes and cancellation still block sending.
- Identify the affected Agent and the specific reason when input is blocked:
  busy, unsent draft, awaiting a response or unverifiable terminal input.
- Bump the bundled Claude Code plugin to 1.3.17 and Codex plugin to 1.1.16 so
  installed older plugin caches can be recognized as needing an update.
- Release validation: focused workflow regressions passed, including bounded
  redraw retries, recognized input states, cancellation, identity failures and
  per-Agent pause reasons. All 117 publisher/COS/installer tests, six Swift
  format checks and both boundary checks passed. Full Swift regression, opt-in
  native Agent/clipboard probes and live tab-switch acceptance were not rerun;
  this release builds macOS only.

## 3.0.131 — Workflow history recovery and deletion

- Restore older workflow ledgers that still reference removed Agent output
  attachments. Migrate schemas 1–3 to schema 4 only after full validation,
  preserving configurations, answers, native turn records, input images and
  content outputs. Unfinished runs still pause after restart. Earlier releases
  cannot read the migrated ledger.
- Show actual workflow startup or loading errors on local and remote clients
  instead of incorrectly asking users to upgrade a compatible Host.
- Add confirmed deletion of completed and ended runs from the shared history
  list. Delete that run and its handoff history while retaining configurations,
  Agent tabs and sessions; active and paused runs must be ended first.
- Release validation: focused workflow regressions passed, including legacy
  ledger migration, rejected-record preservation, startup recovery and native
  Mac deletion confirmation. All 117 publisher/COS/installer tests, eight Swift
  format checks and both boundary checks passed. Full Swift regression, opt-in
  native Agent/clipboard probes and iOS runtime validation were not rerun;
  this release builds macOS only.

## 3.0.130 — Workflow steps, images and shared model shortcuts

- Separate workflow participants from execution steps so several serial steps
  can reuse one Agent conversation. Add an editable development/review/repair
  template, selectable original inputs and upstream results, and loops that
  restart from a chosen step.
- Accept pasted, dropped and selected images in workflow task inputs, with
  bounded preparation and verified chunk uploads. Require explicit Take over
  before typing in workflow terminals; Continue revokes pending human writes.
  Keep reporting requirements in step instructions and injected context concise.
- Breaking change: remove workflow share and workflow.artifact. Agent outputs
  carry text; downstream Agents use agreed workspace paths for files. Workflow
  management now uses protocol version 3; update Host and Viewer together for
  workflow controls. Existing configuration archives remain readable.
- Save model shortcut display preferences on the Host and synchronize revisions
  across clients through existing session updates. Older Hosts retain the local
  Viewer behavior; hidden choices never change the Agent's active model.
- Recover missing Agent descriptors from uniquely matching persistent identities
  only after native history validation, then require explicit Resume. Preserve
  invalidation across restarts so stale identities cannot revive replaced Agents.
- Release validation: 475 focused Swift tests and two opt-in native probes
  passed: Mac image paste/text editing, and a private Codex/Claude review/repair
  loop using deterministic local replies, real image reads and authorized finish.
  All 117 publisher/COS/installer tests and both boundary checks passed. SwiftFormat
  passes for 79 of 81 changed Swift files; the other two retain only verified
  pre-existing violations. Full Swift regression and complete App UI acceptance
  were not rerun; this release builds macOS only.

## 3.0.129 — Checkpoints for stopped terminals

- Use stopped tmux panes' launch directory consistently in live discovery and
  recovery capture. A stopped terminal no longer blocks saving the complete
  workspace checkpoint, including independent Files tabs and model shortcuts.
- Prefer an available absolute directory from the session's live panes, then
  retain a known directory only for the same persistent session identity.
  Sessions without a reliable directory wait for discovery or saved identity;
  they never publish an empty path or inherit another same-named session's path.
- Release validation: all 176 focused Swift tests passed, including a private
  native tmux stopped-pane checkpoint and reload. All 117 publisher/COS/installer
  tests, five Swift format checks and both boundary checks passed. Full Swift
  regression and end-to-end App reboot acceptance were not rerun; macOS only.

## 3.0.128 — Workspace recovery across CLI updates

- Retain the last verified Agent conversation and process evidence through
  transient discovery failures. Invalidate it when a different conversation or
  process is confirmed, and explain manual history recovery when no reliable
  descriptor was saved.
- Resume through the configured CLI when its old executable was removed by an
  update, preserving the recorded conversation, configuration root and allowed
  options. Recheck the selected CLI's version; Codex 0.162.1 and 0.166.0 support
  verified automatic resume, while other versions require explicit Resume.
- Restore each Mac Host/Viewer tab's hidden model/effort choices and original
  defaults with its workspace. Keep preferences through partial recovery and
  offline Viewer state, without overwriting restored edits or changing the
  Agent's active model. Older snapshots retain the existing all-buttons behavior.
- Preserve Mac and test compilation caches for frequent releases. iOS packaging
  and installation now clear only iOS compilation caches after success; use
  --keep-build-cache for repeated device builds. Failed workflows keep caches,
  and installation waits for launch success. Mac-only releases omit iOS
  Simulator builds unless explicitly requested.
- Release validation: all 580 selected Swift tests passed on the unchanged
  filter's rerun. One account timeout test initially exceeded its deadline,
  then passed both alone and in that rerun. Three isolated Codex CLI 0.166.0
  resume scenarios, 251 script/publisher/COS/installer tests, 23 Swift format
  checks and both boundary checks passed. Full Swift regression and end-to-end
  App reboot/recovery acceptance were not rerun; this release builds macOS only.

## 3.0.127 — In-session hook refresh and model switch feedback

- Let model and effort shortcuts revalidate live Host state after cached
  readiness or earlier read failures. Show Switching immediately, prevent
  duplicate requests and explain rejected switches in a failure alert. Background
  polling stays nonmodal, and late failures cannot open an alert in another tab.
- Replace the Codex menu action with Trust and Refresh Hooks. Pending hooks
  still use native approval; already-trusted conversations refresh through an
  enabled, trusted CtrlX UserPromptSubmit hook, confirming its saved off/on
  states without restarting the session. Disabled and foreign hooks stay intact.
- Stop refresh on human takeover or changed process/selection. Attempt verified
  restoration after an ambiguous toggle, and report manual recovery when it
  cannot be confirmed. Close recognized panels before releasing queued input.
  Optional request/result fields keep older Viewers on approval-only behavior
  and prevent older Hosts from implying a confirmed refresh.
- Release validation: 58 focused Swift tests and four private Codex CLI 0.166.0
  Hook runs passed, covering approval, legacy behavior, execution restored by
  refresh and human takeover. Model controls passed native SwiftUI interaction
  tests. All 112 publisher/COS/installer tests, 16 Swift format checks, both
  boundary checks and arm64/x86_64 iOS Simulator compilation passed. Full Swift
  regression, native model CLI fixtures and paired-device UI acceptance were
  not rerun.

## 3.0.126 — Shared quota history and Codex hook feedback

- Retain the latest confirmed shared-account quota when another Host changes
  accounts or routes, and persist account switches immediately. Dashboard pages
  and summaries use the same history without duplicating current Host bindings.
  Historical observations retain their original time, do not trigger current
  quota alerts and yield to fresh provider readings, including quota resets.
- Distinguish newly approved Codex hooks from hooks already trusted by another
  conversation. Explain when the running configuration has not refreshed and
  offer manual in-conversation refresh guidance; older Hosts report unconfirmed
  results rather than implying that their running configuration was refreshed.
- Release validation: 78 focused Swift tests and two opt-in native Hook tests
  passed. Private Codex CLI 0.166.0 fixtures verified approval readback and the
  shared-trust/stale-runtime case, including manual refresh. All 112 publisher,
  COS and installer tests, 19 Swift format checks, both boundary checks and
  arm64/x86_64 iOS Simulator compilation passed. Full Swift regression and
  paired-device UI acceptance were not rerun.

## 3.0.125 — In-session Codex hook approval and iOS tab actions

- Add Trust All Pending Hooks to Codex tab menus on Mac Host, Mac Viewer and
  iOS. An explicit action approves all pending hooks, including other plugins
  and configuration sources, through Codex's native controls and confirms
  persisted trust. It requires verified process/pane identity, idle empty input
  and supported tmux controls; older Hosts hide the action.
- Unify iOS creation under New Tab for Agent, Terminal, Browser, Files and iOS
  Simulator. Resource shortcuts select existing tabs, and unavailable shortcuts
  stay disabled. Independent resources and older pane-scoped Hosts retain their
  respective capability checks.
- On iOS, follow a newly opened child browser page when its parent is visible
  and controlled. Initial/reconnect catalogs, existing pages and read-only or
  background parents preserve the current selection.
- Release validation: focused regression passed with 37 tests reported; its
  initially skipped native Hook test then passed separately at 48, 60 and 140
  columns on Codex CLI 0.165.0, using private configuration and tmux servers.
  All 112 publisher/COS/installer tests, 26 Swift format checks, both boundary
  checks and arm64/x86_64 iOS Simulator compilation passed. Full Swift regression
  and paired-device UI acceptance were not rerun.

## 3.0.124 — API socket recovery and iOS completion state

- Keep serving API requests after transient listener errors, back off on
  resource exhaustion and cleanly stop on fatal errors so the server can restart.
- Bound CLI ping and identify communication to five seconds. Readiness polling
  uses one total deadline across connection, response and pauses; interactive
  editor requests retain their wait for user input, and actions are not replayed.
- On iOS, keep completions unread when their terminal is hidden behind resource
  tabs, outside the current page or in an inactive scene. Only visible, active
  terminals acknowledge completed work; permission, question and plan forms remain.
- Separate custom iOS terminal buttons from built-in controls with a divider.
- Release validation: all 46 focused Swift tests, the isolated SwiftUI completion
  callback fixture and 112 publisher/COS/installer tests passed. The arm64/x86_64
  iOS Simulator compile and both boundary checks passed. SwiftFormat passes for
  ten of eleven changed Swift files; SimulatorCommands retains its existing
  violations. Full Swift regression and paired-device UI acceptance were not rerun.

## 3.0.123 — Recovery, file actions and voice diagnostics

- Show the IPA default-application reminder in a nonmodal window that leaves
  the main window usable and allows normal quit and remote updates. Defer it
  while the app is in the background or the screen is locked.
- Reuse a complete surviving tmux workspace when resuming unfinished recovery,
  preserving ordinary live terminals while retaining checks for placeholders and
  uncertain launches. Bound recovery details in a scrolling list and provide
  Collapse and Keep All Current Terminals actions.
- Add Open in Finder for local Host files and Download and Show in Finder for
  remote previews. Recognize complete parenthesized and OSC 8 repo references
  using the existing path validation and source routing.
- In Debug Mode, allow explicit copying of voice-input debug JSON after a
  successful insertion, including recognition, captured context and correction
  outcome. Evidence stays in memory and is cleared with the input surface.
- Release validation: 272 focused Swift tests, three isolated native UI tests,
  23 plugin tests and 112 publisher/COS/installer tests passed, along with the
  arm64/x86_64 iOS Simulator compile and both boundary checks. SwiftFormat passes
  for 23 of 27 changed Swift files; four retain existing formatting styles,
  with new lines inheriting conditional-compilation indentation in two files.
  Full Swift regression, real reboot and cross-machine acceptance were not rerun.

## 3.0.122 — Tab switching and model control responsiveness

- Cache Host and Viewer session grouping until its source data changes, and
  share sidebar display aggregates so unchanged rows avoid repeated work while
  status, progress, theme and configured fields remain live.
- Show cached model buttons immediately when switching tabs, defer discovery
  for briefly visited tabs and pause polling in hidden or minimized windows.
  Ordinary refreshes keep controls steady; model switches still wait for pending
  reads and perform fresh process, pane and input validation.
- Discover model metadata through an installed CLI when an upgrade removes a
  running Agent's executable, preserving its original environment and settings.
  Failed refreshes retain a valid catalog with a warning; successful refreshes
  clear it. Claude compatibility follows available metadata and native controls.
- Move process-tree parsing off the main actor.
- Release validation: focused model, process, grouping and native sidebar
  regressions passed with 87 tests reported; the opt-in real CLI switching
  fixture was skipped. All 112 publisher/COS/installer tests, arm64/x86_64 iOS
  Simulator compilation and both boundary checks passed. SwiftFormat passes for
  32 of 33 changed Swift files; the remaining sidebar file retains nine existing
  violations. Full Swift regression and physical-iPhone UI were not rerun.

## 3.0.121 — Update diagnostics and Agent resource continuity

- Detect modal dialogs and attached sheets that prevent the Host Mac from
  quitting before starting an update. Report the dialog and installer failure
  reason with its log path, and recheck availability before retrying.
- Keep a running Agent's browser access and simulator caller identity valid
  when a CLI update unlinks its executable. Only a missing-file error permits
  exact supported kernel names; process, conversation and authorization checks
  remain in force, including refusal of unrelated Agents.
- On iOS, open the keyboard when tapping the focused answer and its blank
  padding in Codex asynchronous questions, including promptless and custom-option
  answers. Prose, choices and footer hints retain their existing behavior.
- Release validation: all 58 focused Swift tests, 112 publisher/COS/installer
  tests, the arm64/x86_64 iOS Simulator compile and both boundary checks passed.
  SwiftFormat passes for nine of eleven changed Swift files; the other two
  retain existing violations with no added rule counts. Full Swift regression,
  real-Codex and physical-iPhone UI acceptance were not rerun.

## 3.0.120 — iOS session entry selection

- On ordinary iOS session entry, select a valid terminal instead of reopening
  cached Files selection. Explicit workspace recovery retains the saved choice,
  and later catalog updates preserve the user's current tab.
- Select the first resource automatically only after a complete Host snapshot
  confirms that the session has no terminals. This also handles stale terminal
  recovery markers after the last terminal closes.
- Release validation: all 32 focused Swift tests, two iOS selection script tests
  and 112 publisher/COS/installer tests passed. The iOS Simulator arm64/x86_64
  compile check, all eight Swift file format checks and both boundary checks
  passed. Live iPhone UI acceptance was not rerun.

## 3.0.119 — Installer quit timing and shutdown diagnostics

- Allow the public installer to wait up to 45 seconds for process exit after
  its Quit request returns. The local installer allows 45 seconds for the Quit
  request and exit together, covering the app's 30-second cleanup deadline.
  Neither installer force-kills or replaces an app that is still running.
- Record Quit receipt, cleanup stages and durations, and termination
  authorization in the macOS unified log independently of `LOG_LEVEL`.
  The public installer also retains the Quit result and exit confirmation.
- Release validation: all 10 focused shutdown tests, 32 local-installer tests
  and 112 publisher/COS/public-installer tests passed. All three changed Swift
  files pass SwiftFormat, and both repository boundary checks pass. An actual
  overwrite installation of the running app was not performed.

## 3.0.118 — Model shortcut defaults and compatibility fixes

- Configure model and reasoning-effort shortcut visibility per Codex or Claude
  Provider. New Agent tabs inherit those defaults once; existing tabs retain
  their choices, and Restore Defaults uses the tab's creation snapshot. These
  display settings do not change the Agent's model or reasoning effort.
- Keep model catalogs and readable selections visible on older tmux servers.
  Safe shortcut switching requires a running Host tmux server at version 3.7 or
  newer; older servers explain the requirement and retain native `/model` access.
- Match model shortcut button sizing and styling to Commands and Quick Phrases.
- Recognize Codex questions whose usage-warning footer includes a reset time or
  date, including wrapped lines, while retaining draft and cursor checks.
- Load the default homepage when opening an independent browser tab without a
  URL, and preserve the requested address and focus behavior for explicit links.
- Release validation: focused model, settings, question and browser-opening
  regressions passed with 154 tests reported. A separate isolated tmux 3.7b
  capture/input-guard test also passed; native CLI model switching was not rerun.
  All 24 changed Swift files pass SwiftFormat, and both boundary checks pass.

## 3.0.117 — Codex CLI update compatibility

- Discover compatible Codex model catalogs across CLI updates instead of
  requiring version 0.164.0. Failed discovery and incompatible catalogs report
  the detected CLI version and offer the terminal's native `/model` command.
- Explain how to restore integration when a CLI upgrade removes the executable
  of an already-running Agent: restart the Agent and resume its conversation.
  Reading this status leaves the running conversation active.
- Release validation: focused model and process regressions passed with 32 tests
  reported; the opt-in native CLI switching test was skipped. All four changed
  Swift files pass SwiftFormat, and both repository boundary checks pass.

## 3.0.116 — Resource continuity and Mac interaction fixes

- Preserve Agent browser pages and Simulator ownership across a verified resume
  in the same Host, pane and conversation. Fresh process credentials are required;
  old tokens, forks, other panes and changed conversations cannot inherit access.
- Open terminal-linked resources in their source Mac window, including detached
  windows, and restore a resizable directory/preview divider in Files.
- Improve Mac Agent model controls and refresh scheduling, reduce repeated
  session lookups, and add timing diagnostics for terminal delivery and UI work.
- Extend the existing Codex hook-trust bypass to manual interactive launches in
  new CtrlX zsh terminals. It affects all enabled hooks, preserves explicit
  command options, and does not change command approvals or sandboxing.
- Report default IPA application changes only after verification, with clearer
  pending, cancelled and failure states.
- Add a dedicated iOS resource-tab navigation bar for returning to the source
  pane, switching within its group and opening the tab picker without stealing
  preview gestures.
- Add explicit macOS user temporary-cache cleanup with ownership, identity,
  retention and active-use checks. Keep new E2E build caches inside their
  worktree so the existing idle cleanup can manage them.
- Release validation: the serial Swift regression passed with 4,183 tests
  reported. `StopFinalityEvaluationSuite` was excluded because Apple Intelligence
  is unavailable on this Mac; 12 opt-in or hardware-dependent tests were skipped.
  All 162 cleanup/build/install/skill script tests and 110 publisher/COS/installer
  tests passed, as did native ownership checks, ten asynchronous browser-opening
  cases, both boundary checks, the 14-page website build and the arm64/x86_64 iOS
  Simulator compile check. SwiftFormat passes for 50 of 52 touched Swift files;
  two existing files retain formatting violations. Real Codex resumes,
  paired-device UI and physical-iPhone acceptance were not rerun.

## 3.0.115 — Host bookmarks and Agent model shortcuts

- Save, open and delete browser bookmarks in one persistent Host-owned list,
  shared across its sessions and paired Mac/iOS Viewers. Read-only users can
  manage bookmarks; opening one still requires page control. Older Hosts hide
  the capability-gated entry point.
- Switch supported Codex and Claude models and reasoning effort from Mac Host
  and Viewer terminal status bars. Controls follow the locally focused pane,
  require an idle Agent with an empty composer, and confirm native state without
  changing global defaults.
- Let users choose CtrlX as the default IPA application and route Finder file
  opens, including cold starts, to separate local installer windows. Device
  selection and installation remain explicit user actions.
- Add the hook-trust bypass flag to CtrlX-managed Codex launches, Fork and
  recovery. It applies to all enabled hooks in that process; existing sessions
  can review updated hooks through `/hooks` without restarting.
- Count only unrendered browser audio toward the Viewer playback limit so
  Bluetooth/device output latency does not repeatedly reset the audio queue.
- Add local pinch zoom and panning to iOS read-only Browser and Simulator
  previews, image zoom and text/Markdown reading-size controls to Files previews,
  while preserving remote input and annotation behavior.
- Release validation: the serial Swift regression covered 4,147 tests. Its two
  browser-window fixture failures were corrected with isolated bookmark
  preferences, and all four tests in that suite passed on rerun.
  `StopFinalityEvaluationSuite` was excluded because Apple Intelligence is
  unavailable on this Mac; 12 opt-in or hardware-dependent tests were skipped.
  All 146 build-helper, installer-helper, skill, resource-selection and isolated
  IPA file-open tests passed, together with 110 publisher/COS/installer tests,
  both boundary checks, the 14-page website build, the arm64/x86_64 iOS
  Simulator compile check and the signed Mac Release app build using the original
  custom CEF SDK. The new IPA fixture passes SwiftFormat; three touched
  legacy files retain only pre-existing formatting deviations. Real Agent model
  switching, paired-device UI and physical-iPhone/audio acceptance were not rerun.

## 3.0.114 — Independent resource tabs and explicit Agent access

- Open human Files, Browser and iOS Simulator tabs independently of terminals,
  with stable session identity, ordering, split and detached-window placement,
  and retention when the last terminal closes. Agent resources keep their
  existing pane and process ownership; older peers retain their compatible path.
- Let users temporarily authorize one verified same-session Agent to use a
  human Browser page or Simulator. Human input pauses Agent writes; returning
  control is explicit. Revocation and process/session changes invalidate access
  without closing the human resource. Files offers an explicit path recipient.
- Keep file-link navigation in independent Files tabs and support explicitly
  opening a new Files tab. Ignore late iOS resource-creation results after the
  user changes the selected workspace or tab.
- Keep iOS quick-phrase editors open while editing, including the input panel's
  presentation state.
- Refresh bundled Agent guidance for independent resources and explicit
  Browser/Simulator authorization.
- Release validation: the serial Swift regression passed (4,106 tests), with
  `StopFinalityEvaluationSuite` excluded because Apple Intelligence is unavailable
  on this Mac and 11 opt-in or hardware-dependent tests skipped. All 110
  cleanup/build-helper, skill and resource-selection script tests passed, as did
  both boundary checks, the 14-page website build, the arm64/x86_64 iOS Simulator
  compile check, the native browser rebuild and the signed Mac Release build.
  An isolated production-runtime app passed both browser-engine regressions and
  actual human UI authorization/revocation, including refusal to close a human
  page and loss of access through both engines after revocation. These use native
  identity fixtures, not real Codex. Human pause/return-control and Simulator
  authorization UI were not rerun. New Swift formatting violations are resolved;
  four touched legacy files retain only their pre-existing deviations.

## 3.0.113 — Clearer installation and control status

- Show an explicit success or failure alert after a Mac-to-iPhone IPA install,
  keep result text fully visible, and disable repeated installation after success
  until the installer is reopened.
- Distinguish read-only viewing from active remote control with eye and hand
  icons, status colors, tooltips and accessibility values across Browser,
  Simulator and extension controls.
- Include legacy caches directly under `.build-local/DerivedData/` in idle
  cleanup while preserving applications, build records and the only dependency
  copy when no populated shared cache exists.
- Release validation: the serial Swift regression passed (4,084 tests).
  `StopFinalityEvaluationSuite` was excluded because this Mac is not eligible
  for Apple Intelligence; 11 opt-in or hardware-dependent tests were skipped.
  All 86 cleanup/build-helper tests and 110 publisher, COS and installer tests
  passed, together with both boundary checks, the 14-page website build and
  the arm64/x86_64 iOS Simulator compile check. Five changed Swift files pass
  SwiftFormat; `RemoteBrowserView.swift` retains only its existing formatting
  deviations from `v3.0.112`. Physical iPhone installation and native
  remote-control UI acceptance were not rerun.

## 3.0.112 — Detachable resource tabs

- Let Mac Host and Viewer Files, Browser and Simulator tabs detach into separate
  windows or open through **Open in Separate Window**, then merge or move back
  within the same Host and session without restarting the underlying resource.
- Preserve file, browser and simulator state while tabs move between windows,
  keep source-pane ownership separate from display placement, and return tabs to
  the main window through a dedicated control or when a detached window closes.
- Replace the iOS linked-tab overflow menu with direct source-return and close
  actions, and enlarge Mac workspace tab titles for clearer window identification.
- Release validation: the complete serial Swift regression passed (4,084 tests).
  `StopFinalityEvaluationSuite` and 11 hardware- or Apple Intelligence-dependent
  tests were skipped because their prerequisites were unavailable on this Mac.
  Both boundary checks, the 14-page website build, the signed Mac Release app
  build and the iOS Simulator compile check passed. The new Swift files have no
  SwiftFormat violations; four touched legacy files retain pre-existing
  whole-file formatting deviations. Native cross-window drag/drop acceptance was
  not rerun for this release.

## 3.0.111 — Hidden browser parking window

- Keep background Agent Browser pages attached to a dedicated hidden parking
  window instead of an ordinary borderless window. The parking window is excluded
  from the Window menu, cannot become key or main, and refuses front, back,
  unconditional-front and relative ordering requests.
- Preserve the native parent, page and rendering size when a previously displayed
  page is parked, preventing a deselected page from briefly appearing on the
  desktop while keeping it alive for Viewers.
- Release validation: the complete serial Swift regression passed (4,074 tests;
  `StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), including 8 focused OTLP and parking-window tests.
  Both boundary checks, the 14-page website build and the iOS Simulator compile
  check passed, and the three changed Swift files require no formatting.
  Real desktop visual acceptance of the parking-window behavior was not rerun.

## 3.0.110 — Native iPhone IPA installation

- Install a local IPA on a USB-connected iPhone from the Mac File menu or the
  local Files tab context menu. Mac Host and Viewer both use the current Mac's
  local IPA and USB device, without Relay or remote-device control.
- Validate the package, selected device, pairing and installation result, with
  bounded logs, cancellation, a single concurrent installation per Mac and
  private temporary-copy cleanup. Bundle fixed-version, SHA-256-verified
  `ideviceinstaller` and `libimobiledevice` components and their licenses so
  users do not need Xcode, Homebrew or Apple Configurator.
- Fix browser click acknowledgement and cold screenshots: plain screenshots no
  longer take an interactive snapshot first, and failed engine operations report
  a sanitized stage, elapsed time and failure category without replaying clicks.
- Route linked tabs back to their exact source pane in either split, adapt source
  action and rename labels, and clarify browser link destinations across Mac and
  iOS.
- Release validation: the complete serial Swift regression passed (4,072 tests;
  `StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac). Both boundary checks, the 14-page website build and
  the iOS Simulator compile check passed. No new SwiftFormat violations were
  introduced; remaining whole-file deviations predate this release. Physical
  iPhone installation and launch passed before the cancellation follow-up; that
  follow-up passed 21 focused tests and fake-device cancellation checks but did
  not repeat a physical-device installation.

## 3.0.109 — Workflow-to-terminal navigation

- Make Agent nodes in workflow configuration and run pages navigate directly to
  their bound terminal tabs. Mac restores the owning main or detached window,
  split layout and pane; iOS restores the matching session, tab and pane.
- Add View Workflow to Agent tab context menus, opening the instance's active run
  or returning to the configuration or finished run previously opened from that
  terminal. Keep workflow navigation state across page closes without requiring
  another Host picker selection.
- Preview content-node output formats from configuration and completed round
  output from runs, with waiting reasons shown before execution.
- Remember an optional default session for Agents created by a workflow. Persist
  the discovered session and tmux server identity, require reselection when it is
  unavailable, and never substitute a same-named session.
- Prevent delayed workflow-start responses from changing navigation after leaving
  the originating configuration while retaining any run confirmed by the Host.
- Release validation: the complete serial Swift regression passed (4,063 tests;
  `StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did the focused workflow navigation and
  configuration tests. Both boundary checks, the 14-page website build and the
  iOS Simulator compile check passed. No new SwiftFormat violations were
  introduced; the remaining `MainView.swift` whole-file deviations match
  `v3.0.108`. Physical-device and real terminal click/focus acceptance remain
  pending.

## 3.0.108 — Detached session windows and standalone previews

- Detach an entire macOS session into a workspace window by dragging its sidebar
  row or choosing Open in New Window. Session windows preserve tab selections and
  split layouts, focus an existing window instead of duplicating it, and return
  the workspace to the main window when closed.
- Preserve live Git selections, drafts, pending snapshot state and Agent Simulator
  ownership while sessions and panes move between windows.
- Open artifact previews in independent, movable macOS windows so images,
  Mermaid and Markdown can remain visible on another Space while the workbench
  stays interactive.
- Keep idle-session recency across Host restarts by seeding sorting from durable
  tmux window activity.
- Allow vertical scrolling over horizontally scrolling Markdown code blocks in
  file previews.
- Reveal and edit stored custom Provider API keys from Agent settings with an
  explicit visibility toggle.
- Release validation: the complete serial Swift regression passed (4,053 tests;
  `StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did 110 focused window, recovery, sorting and
  preview tests. Both boundary checks, the 14-page website build and the iOS
  Simulator compile check passed. No new SwiftFormat violations were introduced;
  remaining whole-file deviations predate this release.

## 3.0.107 — Remote update checks and installer progress

- Let capable Mac and iOS Viewers ask a Host to refresh its CtrlX update feed,
  then show the resulting Host-owned availability and install or retry the exact
  checked release. The command is separately capability-gated; Viewers cannot
  choose a feed or supply an installer URL.
- Show determinate installer download progress in the foreground update window
  and settings by following the DMG's actual growth against its HTTPS
  `Content-Length`, with an indeterminate fallback when the size is unknown.
- Bump both bundled agent plugin versions so cached installations refresh
  hook-delivered guidance for non-Git file references.
- Release validation: the complete serial Swift regression passed (4,039 tests;
  `StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac). The changed Swift files passed SwiftFormat, both
  boundary checks passed, and the 14-page website build and iOS Simulator
  compile check succeeded.

## 3.0.106 — Browser audio and attention badges

- Stream embedded browser page audio to paired Mac and iOS Viewers over the
  existing E2EE connection. Audio is capability-gated, scoped to the active
  page/control lease, encoded as 48 kHz stereo AAC, and bounded end to end so old
  samples are dropped instead of accumulating playback delay.
- Preserve Host page playback before and after remote audio control, including
  takeover while a page is already playing; mute, release, tab changes and lease
  loss stop or restore the correct sink without leaking audio to sibling pages.
- Show attention badges directly on both local and remote Mac window tabs.
- Share one terminal/pane metadata model between iOS Live Terminal and quick
  actions so voice input receives the same session, window, command and path
  context regardless of entry point.
- Open macOS artifact preview sheets larger and make them user-resizable, with
  minimum and preferred sizes that adapt to the available screen area.
- Release validation: the complete serial Swift regression passed (4,036 tests)
  (`StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did the native Agent Browser runtime build, the
  browser audio buffer test, both boundary checks, the 14-page website build and
  the iOS Simulator compile check. SwiftFormat passed for the other 28 changed
  Swift files; the pre-existing whole-file `#if` indentation deviation in
  `RemoteBrowserView.swift` was not introduced by this release.

## 3.0.105 — Foreground update progress

- Show update checking, preparation, installer launch and failure states in a
  dedicated foreground window instead of leaving long-running Mac updates
  without visible feedback.
- Keep the progress window synchronized with the shared update service so
  manually triggered and background update checks expose the same status.
- Cover the new installation-error state in the update service tests.
- Release validation: the complete serial Swift regression passed
  (`StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did both boundary checks, SwiftFormat, the
  14-page website build and the iOS Simulator compile check.

## 3.0.104 — Claude Provider effort and context window

- Add optional reasoning-effort selection to Claude Code custom Providers and
  pass the selected value to New Agent, Fork and recovery launches.
- Add an optional context-window setting that exports
  `CLAUDE_CODE_MAX_CONTEXT_TOKENS` for custom models and clears it when the
  official Claude Provider is selected.
- Persist both settings with the existing Provider configuration while keeping
  older Hosts and Viewers compatible with their default behavior.
- Release validation: the complete serial Swift regression passed
  (`StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did both boundary checks, SwiftFormat and the
  14-page website build.

## 3.0.103 — Codex Provider models and stable Fork menus

- Add optional reasoning-effort selection to custom Codex Providers and apply it
  consistently to New Agent, Fork and recovery launches.
- Generate a credential-free per-Provider model catalog from the installed Codex
  CLI so the native `/model` command exposes the configured model and reasoning
  levels.
- Build Fork and window context menus from stable native menu snapshots so
  choosing a destination does not tear down the open SwiftUI menu.
- Release validation: the bounded serial Swift regression passed with 4,020
  tests (`StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did both boundary checks, SwiftFormat, the 14-page
  website build, the iOS Simulator compile check and the signed Mac Release
  package published through COS.
- Mac distribution is build 36 through COS, using an Apple Development signature
  without notarization. Publication signs and archives both `mac.sh` and the
  detached `mac.sh.sig`, then verifies the public pair before promotion.

## 3.0.102 — Settings sidebar crash mitigation

- Move Settings navigation out of the native toolbar into a sidebar-adaptable
  layout, avoiding the AppKit toolbar item layout loop seen in the 3.0.100 crash
  report.
- Include 3.0.101's clearer App update feedback, including checking, preparing,
  installing, up-to-date and failure states in the App menu.
- Release validation: the bounded serial Swift regression passed with 4,018
  tests (`StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did both boundary checks, SwiftFormat, the 14-page
  website build, the iOS Simulator compile check and the signed Mac Release
  package published through COS.
- Mac distribution is build 35 through COS, using an Apple Development signature
  without notarization. Publication signs and archives both `mac.sh` and the
  detached `mac.sh.sig`, then verifies the public pair before promotion.

## 3.0.101 — Clear update feedback

- Show checking, preparing, installing, up-to-date and failure states in the App
  menu instead of silently reverting after an update action.
- Present the result of user-initiated checks and confirm that CtrlX will quit
  and relaunch before starting an available update.
- Route install actions and update failures through Settings when an in-place
  update is unavailable.
- Release validation: the complete 4,018-test serial Swift regression passed
  (with `StopFinalityEvaluationSuite` skipped because Apple Intelligence is
  unavailable on this Mac), as did both boundary checks, SwiftFormat, the
  14-page website build and the iOS Simulator compile check.
- 3.0.101 build 34 was built locally but not published; it is superseded by
  3.0.102 with the Settings crash mitigation.

## 3.0.100 — Multi-Agent workflows

- Add manual single-Host multi-Agent workflows on Mac Host, Mac Viewer and iOS,
  with existing or newly created Agent tabs, per-role instructions and
  attachments, fan-out/join connections and bounded repeat rounds.
- Add content nodes that combine upstream outputs and forward text, skills or
  attachments without an Agent, plus durable handoffs and Host-owned execution,
  authorization, recovery and native completion tracking.
- Support text, image, video and audio workflow inputs, including reviewed media
  conversion and explicit attachment handoff.
- Simplify Agent provider naming in settings and keep Viewer-initiated app update
  actions responsive and retryable.
- Preserve the installed Relay URL and auto-connect preference across app updates
  and reinstalls.
- Release validation: the complete 4,018-test serial Swift regression passed
  (with `StopFinalityEvaluationSuite` skipped), as did both boundary checks,
  SwiftFormat, the 14-page website build, the iOS Simulator compile check and the
  signed Mac Release app build. Offline publisher, COS and installer regressions
  passed.
- Mac distribution is build 33 through COS, using an Apple Development signature
  without notarization. Publication signs and archives both `mac.sh` and the
  detached `mac.sh.sig`, then verifies the public pair before promotion.

## 3.0.99 — Signed in-app updates

- Replace the runtime Sparkle updater with a Host-owned macOS update flow that
  verifies the Qcloud `mac.sh` bytes against the bundled Ed25519
  `SUPublicEDKey` before downloading the installer.
- Surface verified app-update state on Mac, remote Viewer and iOS, with a
  Host-gated install action and consistent progress/error reporting.
- Apply the same reminder-expiry policy to App, Plugin and CLI updates while
  removing Sparkle from the application runtime and dependency graph.
- Release validation: the complete serial Swift regression, 58 publisher and
  20 COS tests, both boundary checks, SwiftFormat, the 14-page website build,
  the iOS Simulator compile check and the signed Mac Release app build passed.
- Mac distribution is build 32 through COS, using an Apple Development signature
  without notarization. Publication signs and archives both `mac.sh` and the
  detached `mac.sh.sig`, then verifies the public pair before promotion.

## 3.0.98 — Expanded Fork directory picker

- Open the Other Directory path picker automatically when the shared Mac/iOS
  Fork panel appears and when its source changes, avoiding an extra click.
- Keep Current Directory and New Worktree panels collapsed so path browsing is
  shown only for the destination that uses it.
- Release validation: 43 focused Fork/window-tab tests and the complete
  3,779-test serial Swift regression passed. The Apple Intelligence
  `StopFinality` suite was skipped because this Mac reports `deviceNotEligible`.
  The changed Swift file passed SwiftFormat, both boundaries passed, and the
  14-page website build, iOS Simulator compile check, signed Mac Release build
  and all 63 offline publisher/COS tests succeeded.
- Mac distribution is build 31 through COS, using an Apple Development signature
  without notarization. Publication verifies source metadata, signatures and the
  complete public download before installer promotion.

## 3.0.97 — Fork destination menu

- Separate **In Current Directory**, **In Other Directory…**, and **In New
  Worktree…** in the shared Mac/iOS Fork menu. Current-directory Fork no longer
  asks for a target path.
- Keep Other Directory's typed and browsed Host path selection, validation and
  capability gating, while preserving the existing worktree review flow.
- Carry the selected Fork destination through window-tab actions so remote and
  linked-tab operations target the intended window.
- Release validation: 43 focused Fork/window-tab tests and the complete
  3,779-test serial Swift regression passed. The Apple Intelligence
  `StopFinality` suite was skipped because this Mac reports `deviceNotEligible`.
  Changed Swift files passed SwiftFormat, both boundaries passed, and the
  14-page website build, iOS Simulator compile check, signed Mac Release build
  and all 63 offline publisher/COS tests succeeded.
- Mac distribution is build 30 through COS, using an Apple Development signature
  without notarization. Publication verifies source metadata, signatures and the
  complete public download before installer promotion.

## 3.0.96 — Browser control focus handoff

- Keep the iOS Browser keyboard button available after control is released;
  pressing it takes control and shows the keyboard.
- Restore Mac Browser canvas focus only for an explicit takeover or navigation,
  so releasing control no longer steals focus from the address field.
- Wait for a pending release request before retaking control, preventing stale
  ownership when release and takeover overlap.
- Release validation: 22 focused Browser tests and the complete 3,779-test
  serial Swift regression passed. The Apple Intelligence `StopFinality` suite
  was skipped because this Mac reports `deviceNotEligible`. Brand and technical
  boundaries passed, as did the 14-page website build, the iOS Simulator compile
  check, the signed Mac Release build and all 63 offline publisher/COS tests.
- Mac distribution is build 29 through COS, using an Apple Development signature
  without notarization. Publication verifies source metadata, signatures and the
  complete public download before installer promotion.

## 3.0.95 — Browser navigation and iOS tab attention

- Open new Host browser tabs at Google. Accept Chrome-style address-bar input:
  explicit URLs navigate, plain text becomes a Google search, and credential
  URLs are rejected before navigation.
- Complete unfinished pointer presses when stale Browser Viewer input is
  rejected. Retain the lease only when the Host advertises stale-pointer
  cleanup, including across reconnects.
- Show attention badges on iOS window tabs when an Agent in that window is
  waiting for the user. Reuse linked tabs from window shortcuts and create only
  the active tab kind.
- Gate explicit iOS Simulator creation on a Host capability so older Hosts
  cannot silently reuse their default device.
- Present Browser and Simulator control ownership as compact lock buttons, and
  remove the duplicate iOS extension-window toolbar entry.
- Release validation: the full parallel Swift regression completed with only
  the expected Apple Intelligence `StopFinalityEvaluations` failure because
  this Mac reports `deviceNotEligible`. A PTY-induced interactive-zsh suspension
  and parallel contention were isolated to test launch conditions; the affected
  targets passed focused serial reruns, including 1,760 ServerFeature tests in
  no-TTY mode and 793 Common tests. Brand and technical boundaries passed, as
  did the 14-page website build, the iOS Simulator compile check and the signed
  Mac Release build. All 63 offline publisher/COS tests passed.
- Mac distribution is build 28 through COS, using an Apple Development signature
  without notarization. Publication verifies source metadata, signatures and the
  complete public download before installer promotion.

## 3.0.94 — Simulator ownership and iOS toolbar cleanup

- Keep Simulator device ownership immutable. Agents can no longer adopt a
  human-created default or pending device; they must create their own device with
  `ctrlx ios open --new`. Human access to Agent-created devices remains available.
- Remove the obsolete tmux prefix and split-pane shortcut buttons from the iOS
  terminal bar.
- Release validation: the full parallel Swift regression completed, with only
  the expected Apple Intelligence `StopFinalityEvaluations` failure because this
  Mac reports `deviceNotEligible`. Three contention-sensitive installer and file
  tests failed in parallel and passed on focused serial rerun after stopping stale
  test-only tmux servers. Brand and technical boundaries passed, as did the
  14-page website build, the iOS Simulator compile check and all 63 offline
  publisher/COS tests.
- Mac distribution is build 27 through COS, using an Apple Development signature
  without notarization. Publication verifies source metadata, signatures and the
  complete public download before installer promotion.

## 3.0.93 — Linked source actions and browser permissions

- Resolve terminal file links in non-Git workspaces, including root-relative
  destinations and artifact previews, while keeping link handling scoped to the
  originating Host workspace.
- Add Mac actions that return linked browser, file and simulator tabs to their
  source terminal, and reuse the iOS window shortcut bar for linked tabs.
- Require explicit per-tab approval before browser pages use local network
  services. Make human-created browser tabs explicit and keep Agent control
  separate from the browser's shared profile.
- Expose Chrome settings and password-manager entries, and present extension
  windows as a distinct Host/Viewer surface.
- Add Agent update reminders and quota-recovery banners in Agents settings and
  the Dashboard.
- Allow Agent Fork to use a user-selected arbitrary directory while preserving
  Provider configuration and conversation ownership.
- Release validation: the bounded serial Swift regression passed with 3,762
  tests across 530 suites. Nine opt-in probes were skipped. The
  `StopFinalityEvaluations` benchmark was excluded because this Mac reports
  Apple Intelligence `deviceNotEligible`; a parallel trial also exposed two
  native file tests that passed on focused serial rerun.
- Brand and technical boundaries passed, as did all 63 offline publisher/COS
  tests.
- Mac distribution is build 26 through COS, using an Apple Development signature
  without notarization. Publication verifies source metadata, signatures and the
  complete public download before installer promotion.

## 3.0.92 — Custom Agent Providers and iOS quick actions

- Add Keychain-backed custom Codex and Claude Code API Providers, with Provider
  selection, defaults and management UI. Keep credentials out of Viewer messages,
  settings and recovery snapshots, and allow Fork to preserve a conversation's
  home while changing its Provider.
- Deliver Agent launch environments in pane-scoped tmux payloads. Remove the
  payload after login startup, on interruption and after recovery so credentials
  cannot appear in process arguments, leak between windows or persist in the
  interactive shell.
- Normalize Markdown heading link targets and restore terminal file links that
  hand off into artifact previews.
- Move screenshot annotation capture into browser and simulator tab toolbars.
- Limit horizontal trackpad tab switching to terminal and Git content so browser,
  Files and Simulator panes retain their own gestures.
- Add New Agent and New Terminal quick actions to the iOS terminal toolbar.
- Release validation: the bounded serial Swift regression passed with 3,733
  tests across 527 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. An initial attempt stopped before
  tests on a stale SwiftPM artifact path from the renamed worktree; a second run
  reached 1,200 passes before stale test tmux servers exhausted macOS PTY
  capacity. After repairing the cache and stopping only test tmux sockets, the
  unchanged rerun passed.
- Both boundary checks, the 14-page website build and 89
  publisher/COS/installer tests passed. SwiftFormat reports 1,927 findings in six
  previously flagged browser/simulator views versus 1,926 on their `v3.0.91`
  baseline; the added findings are the inserted lines inheriting the same
  whole-file parser state, with no standalone new rule issue.
- Mac distribution is build 25 through COS, using an Apple Development signature
  without notarization. Publication verifies source metadata, signatures and the
  complete public download before installer promotion.

## 3.0.91 — Artifact previews and patched CEF support

- Preview Markdown, image and Mermaid terminal-file links in a shared
  Host/Viewer artifact sheet. Keep preview routing bound to the originating
  pane, sanitize rendered Markdown with bundled assets, and restore iOS terminal
  keyboard state after chained previews.
- Refresh iOS dashboard quota state promptly after reconnecting.
- Allow the Agent Browser build to use a matching full-source CEF runtime from
  ignored local configuration. Validate SDK layout, version, commit and framework
  provenance, and clear stale CMake output when the runtime changes.
- Release validation: the bounded serial Swift regression passed with 3,703
  tests across 526 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. An initial PTY run was stopped after
  an interactive-zsh fixture paused under terminal job control; the unchanged
  no-PTY rerun passed.
- Both boundary checks, the 14-page website build, 63 publisher/COS/installer
  tests and SwiftFormat checks over all 15 changed Swift files passed.
- Signed iOS device-SDK Release and Mac distribution builds passed. Mac
  distribution uses build 24 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.
- CEF local startup and Baidu public-entry evidence was not rerun for this
  package. ENV/Volcengine site acceptance and physical-iPhone or paired-Viewer
  UI acceptance remain pending.

## 3.0.90 — Linked tab actions on iOS

- Add resource-specific iOS More and Tabs menus, keeping linked browser,
  file and simulator actions associated with their source terminal pane.
- Allow explicit closing of Host simulator tabs from iOS when the Host
  advertises support. Validate the current tab/session/owner, finish recording
  and device shutdown, and preserve later tab selections when replies arrive.
- Clarify terminal close labels and preserve final-terminal session confirmation.
- Release validation: the bounded serial Swift regression passed with 3,676
  tests reported across 522 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. The first run stalled waiting for a
  socket-test reader to exit; the unchanged full retry passed, including that test.
- Both boundary checks, the website build and 89 publisher/COS/installer tests
  passed. SwiftFormat retains 288 existing findings on unchanged lines in six
  files, matching the source review. All 31 reviewed file hashes match.
- The earlier isolated UI attempt stopped before feature steps when Host
  settings failed to open; it is not passing UI evidence. Physical-iPhone and
  paired Viewer feature acceptance were not rerun during release validation.
- Signed Mac and iOS device-SDK Release builds passed. Mac distribution uses
  build 23 through COS, with signature, source metadata and complete
  public-download integrity checks before installer promotion.

## 3.0.89 — Browser extension access and iOS question input

- Open extension settings directly and route Chrome Web Store links into
  workspace browser tabs, preserving Host/Viewer control and older-peer behavior.
- Add opt-in browser recording diagnostics, with bounded lifecycle/resource
  records that stop when debugging is disabled. Refresh bundled browser skills.
- Adapt Codex light colors to dark terminal themes, unify Agent notification
  titles/subtitles, and open the iOS keyboard from Codex answer and notes areas
  while retaining terminal selection, link and text-composition behavior.
- Prepare and correct the CEF extension-header compatibility patch; its source
  and experimental validation do not replace the distributed CEF runtime.
- Release validation: the bounded serial Swift regression passed with 3,675
  tests reported across 522 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. Both boundary checks, the website
  build, 89 publisher/COS/installer tests and the CEF patch's lightweight
  callback/continuation checks passed.
- Reused native extension, recording-diagnostic and iOS keyboard acceptance
  after checking source hashes and reviewing later changes for impact. The
  keyboard's 16 native regression checks match the current implementation.
  Live remote Codex, cross-machine Viewer and APNs acceptance were not rerun.
  Two already-committed Swift files retain 799 formatting findings.
- Signed Mac and iOS device-SDK Release builds passed. Mac distribution uses
  build 22 through COS, with signature, source metadata and complete
  public-download integrity checks before installer promotion.

## 3.0.88 — Background browser recording

- Add Host-owned background H.264 recording through `record-start`,
  `record-status` and `record-stop`, with a maximum duration of ten minutes.
  Keep page navigation, Agent actions and Viewer control available during capture.
- Write bounded viewport samples directly to private MP4 files. Preserve owner
  isolation and stale-recording checks, and finalize recordings on manual stop,
  duration expiry, tab close, Agent exit or normal Host shutdown.
- Release validation: the bounded serial Swift regression passed with 3,645
  tests reported across 517 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. Both boundary checks, changed Swift
  file formatting, the website build and 89 publisher/COS/installer tests passed.
- All 16 implementation and test/documentation hashes match the existing
  600-second production-runtime recording and Viewer/control/legacy-recording
  acceptance. The accepted video hash also matches. This evidence is reused;
  physical Viewer devices and a live Codex reasoning session were not retested.
- Signed Mac and iOS device-SDK Release builds passed. Mac distribution uses
  build 21 through COS, with signature, source metadata and complete
  public-download integrity checks before installer promotion.

## 3.0.87 — Split terminal focus and iOS navigation

- Fit a terminal to its current split viewport when programmatic focus returns,
  including after a remote terminal finishes loading. Keep mouse gestures on
  the completed-click path so selection, links, mouse-reporting applications
  and text composition cannot trigger an early resize.
- Move iOS window actions below the selected tab title and put per-pane Touch
  Mode in the terminal menu. Keep the keyboard accessory focused on input keys
  with the published SwiftTerm fork revision pinned in both dependency locks.
- Organize iOS settings into focused connection, terminal, keyboard, voice,
  sync, session-default and About pages while preserving stored preferences
  and credentials. Keep the Mac voice-settings presentation unchanged.
- Release validation: the bounded serial Swift regression passed with 3,642
  tests reported across 516 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. Both boundary checks, the website
  build and 89 publisher/COS/distributed-installer tests passed.
- Implementation hashes match the existing 12-case native focus-gesture probe
  and iOS touch-mode acceptance. The iOS settings review also matches the current
  source; physical-iPhone and full paired Mac UI acceptance were not rerun.
  SwiftFormat reports 132 existing findings in four already-committed files.
- Signed Mac and iOS device-SDK Release builds passed. Mac distribution uses
  build 20 through COS, with signature, source metadata and complete
  public-download integrity checks before installer promotion.

## 3.0.86 — Stable remote clipboard feedback

- Show copy, clipboard-read and paste confirmations as a non-interactive
  overlay in remote browser and simulator views on Mac and iOS. Repeated
  clipboard operations and clearing feedback preserve the canvas size,
  position, image scale and input focus.
- Release validation: the bounded serial Swift regression passed with 3,638
  tests reported across 516 suites, including four native AppKit/SwiftUI
  layout and input cases. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded.
- Both boundary checks, the website build and 89 publisher/COS/distributed-
  installer tests passed. The new helper and regression test pass SwiftFormat;
  the two existing remote views retain 732 pre-existing formatting findings.
  Physical-iPhone clipboard interaction and paired Viewer UI acceptance
  were not rerun as part of release validation.
- The signed iOS device-SDK Release build passed. Mac distribution uses build
  19 through COS, with signature, source metadata and complete public-download
  integrity checks before installer promotion.

## 3.0.85 — Browser focus and passkey sign-in

- Keep Agent browser creation, navigation, page input and popups in the
  background without changing the user's selected workspace or native keyboard
  focus. Preserve explicit page reveal, human tab selection and extension-window
  presentation in both browser engines.
- Declare Bluetooth usage in the Mac Host for nearby-device passkey sign-in.
  Prevent macOS from terminating CtrlX when Chromium initializes Bluetooth;
  permission remains controlled by the system prompt.
- Release validation: the bounded serial Swift regression passed with 3,637
  tests reported across 515 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. Both boundary checks, the website
  build, 89 publisher/COS/distributed-installer tests, the Bluetooth privacy
  regression and SwiftFormat checks for the two changed Swift files passed.
- Reused isolated browser background-input and external-application acceptance
  evidence after verifying all relevant source hashes (49 and 21 checks,
  including setup and completion). Bluetooth permission allow/deny evidence
  also matches the current implementation; full Qovery sign-in and paired
  Mac/iPhone UI acceptance were not rerun.
- The signed iOS device-SDK Release build passed. Mac distribution uses build
  18 through COS, with signature, source metadata and complete public-download
  integrity checks before installer promotion.

## 3.0.84 — Pane-linked tabs and Viewer clipboard

- Group file, browser and simulator tabs by their source terminal pane on Mac
  and iOS. Keep navigation within the group, return to the source terminal at
  either boundary and preserve mixed tab order across reconnects.
- Align Mac tab swipes with visual tab positions and improve selected-tab
  contrast in light themes. Make Mac Git tabs explicitly opened and closable.
- Add Files, Browser, iOS Simulator and Fork shortcuts to iOS terminal rows.
  Allow a Viewer to open the source pane's simulator on the Host, reusing its
  existing device and rejecting stale file-link responses.
- Support explicit text and image copy/paste in Host file, browser and
  simulator tabs from Mac and iOS Viewers. Preserve original JPEG data, bound
  the encoded payload and verify simulator clipboard revisions and completed
  writes before forwarding paste.
- Restore clipboard forwarding after tmux pipe disconnections without adding
  another terminal byte stream.
- Hide accounts that do not support quota queries, including API accounts,
  from the Mac titlebar and its overflow count; retain them in Dashboard.
- Release validation: the bounded serial Swift regression passed with 3,637
  tests reported across 515 suites. Nine opt-in probes were skipped and Apple
  Intelligence evaluations were excluded. Both boundary checks, the website
  build and 89 publisher/COS/distributed-installer tests passed.
- Fresh native titlebar, tab-drop and simulator-clipboard fixtures passed.
  Earlier native browser and simulator acceptance evidence was retained after
  verifying the relevant source hashes; paired Mac/iPhone UI acceptance was
  not rerun. SwiftFormat still reports 2,265 findings in 24 already-committed
  files touched since the previous release; packaging does not reformat them.
- The signed iOS device-SDK Release build passed. Mac distribution uses build
  17 through COS, with signature, source metadata and complete public-download
  integrity checks before installer promotion.

## 3.0.83 — Quota shortcuts and reliable terminal navigation

- Show compact account quota rings in Mac local, remote and detached workbench
  titlebars, with hover summaries, pinned details and overflow at narrow widths.
  Reuse Dashboard account identity, freshness rules and existing polling.
- Show connection, pending-session and low-quota status in the iOS Dashboard
  entry. Preserve cross-Host identities and combine attention and quota alerts.
- Add vertical swipes on the iOS status and first input-control rows: swipe up
  opens Tabs and swipe down hides the keyboard. Preserve ordinary taps,
  horizontal scrolling, held buttons, drafts and excluded input surfaces.
- After closing the selected terminal, select the first surviving terminal tab
  and preserve pane identity through tmux renumbering and state/reply ordering.
  Confirm before closing the final session window, including an idle shell;
  keep background tabs, split workspaces and reconnect recovery independent.
- Recognize repository links wrapped within Codex table columns while bounding
  hit targets to the link fragments and rejecting cross-column continuations.
- Observe the process-provenance test fixture's exit asynchronously. Remove its
  blocking cleanup wait while retaining process identity and configuration checks.
- Release validation: the bounded serial Swift regression passed with 3,600
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Two earlier runs stalled in the process-provenance fixture's
  blocking cleanup. After the fixture fix, its three focused tests and the
  complete same-scope regression passed, including the live-process probe.
- Four fresh isolated Mac titlebar interaction cases passed, covering main and
  detached windows, quota details, narrow layouts and system double-click actions.
  Both boundary checks, 89 publisher/COS/distributed-installer tests, website
  build and changed-line SwiftFormat checks passed. There are 180 pre-existing
  format findings in three files and one existing personal shell-wrapper
  argument-forwarding failure; the distributed installer passed all 26 tests.
- Signed Mac and iOS device-SDK Release builds passed. Physical-iPhone UI and
  full paired-Mac runtime acceptance were not rerun in this release validation.
- Distribution: Mac build 16 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.82 — Reliable quotas, Codex questions and Mac light themes

- Prevent Codex quota queries from stalling during child-process cleanup. Observe
  exit asynchronously within the existing 20-second deadline; retain the last
  quota and observation time on failure, with an explicit timeout status.
- Isolate Host account queries per plugin so a slow provider cannot stop other
  accounts refreshing. Keep the one-minute query interval, mark overdue sources
  unavailable and discard responses from removed or stopped sources.
- Normalize unwritten terminal cells and resolve Unicode graphemes when reading
  Codex question prompts on Mac and iOS. Preserve actual drafts, cursor guards
  and the terminal buffer; improve recognition diagnostics without logging text.
- Apply the shared Codex light-theme color adaptation to local, remote and
  detached Mac terminals. Repaint existing content when the theme or Agent
  changes, retaining inverse-video contrast and original terminal data.
- Replace a blocking cleanup wait in the tmux Fit test fixture with the existing
  asynchronous process runner, preserving its layout and ownership assertions.
- Release validation: the bounded serial Swift regression passed with 3,570
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. All 24 focused tests passed, including repeated quota queries,
  timeout/cancellation, terminal recognition, native Mac color rendering and
  tmux layout preservation. Three fresh theme screenshots were reviewed.
- Both boundary checks, 89 publisher/COS/distributed-installer tests, website
  build and changed-line SwiftFormat checks passed. There are 54 existing format
  findings in the Mac terminal file and one existing personal shell-wrapper
  argument-forwarding failure; the distributed installer passed all 26 tests.
- Signed Mac and iOS device-SDK Release builds passed. Expired local iOS
  provisioning profiles were renewed through Xcode automatic signing. Physical
  iPhone UI interaction and multi-Mac runtime acceptance were not rerun here.
- Distribution: Mac build 15 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.81 — Dashboard quicklook, quota alerts and iOS terminal input

- Show waiting panes, account quota summaries and Dashboard access in the Mac
  status menu. Share foreground quota monitoring with iOS and notify once when
  verified fresh account data crosses to 10% remaining. Deduplicate shared
  accounts and quota cycles; ignore stale, offline and conflicting observations.
- Preserve iOS notification navigation when switching sessions from Dashboard.
- Improve Codex text and surface contrast on light iOS terminal themes while
  preserving reverse-video colors. Let plain-terminal taps toggle the keyboard
  without changing link, selection or mouse-reporting behavior.
- Pin the published SwiftTerm explicit-color transform revision in both Apple
  dependency locks; terminal data remains unchanged by display adaptation.
- Release validation: the bounded serial Swift regression passed with 3,558
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. The first run stalled in an existing process-cleanup wait;
  the identical-scope rerun passed, including that probe. Both boundary checks,
  89 publisher/COS/distributed-installer tests, 22 bundled-skill tests, the
  production-callback notification navigation regression, website build and
  changed-file SwiftFormat passed. One separate personal shell-wrapper test
  failed because the local ctrlx-install function does not forward arguments;
  the distributed installer passed all 26 of its tests.
- Signed Mac and iOS device-SDK Release builds passed. A same-source signed Mac
  Debug build passed all 58 isolated Host/Viewer menu and Dashboard steps;
  fresh screenshots were reviewed. Physical-iPhone UI interaction and real
  system-notification delivery were not exercised by this release validation.
- Distribution: Mac build 14 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.80 — Multi-host Dashboard and native Agent CLI maintenance

- Add a shared Mac/iOS Dashboard for Agent account quotas, Host CPU/memory/disk
  and collected usage. Deduplicate shared accounts and Host identities, preserve
  source timestamps, distinguish unavailable/stale data and gate older peers.
- Add Mac Agent Setup with bounded startup detection, explicit native Codex and
  Claude Code installation, managed updates and launch repair. Verify official
  signatures before removing quarantine, preserve working/custom commands and
  refresh guarded settings after successful path repair.
- Give iOS its own terminal theme setting, independent of Mac Host appearance,
  and apply the shared palette to active terminals without restarting sessions.
- Update the Mac installer to skip an already verified identical build, support
  explicit force/verbose flags and retain detailed installation logs locally.
- Release validation: the bounded serial Swift regression passed with 3,544
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 90 publisher/COS/installer tests, 22
  bundled-skill tests, the website build, signed Mac Release and iOS device-SDK
  Release builds passed. Eight Agent Setup offscreen UI cases passed; the
  same-source signed Mac Debug build passed the 57-step Dashboard Host/Viewer
  scenario with isolated state, tmux sockets and a private Relay. Reviewed the
  fresh Agent Setup and Dashboard screenshots. Live CLI installation/update,
  cross-machine and iPhone UI acceptance were not run. SwiftFormat reports 46
  existing findings in two files, identical to 3.0.79 and outside changed lines.
- Distribution: Mac build 13 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.79 — Mac themes, browser app handoff and layout diagnostics

- Add Codex Light for Mac local, remote and detached workspaces, with a shared
  terminal/sidebar/tab palette and readable ANSI colors. Agent-emitted RGB
  colors and Agent syntax-theme settings remain independent.
- Allow human-activated application links in the embedded browser to open the
  registered app on the Host Mac. Preserve the original webpage, report launch
  results to Viewers and reject automatic or Agent-originated handoffs.
- Capture private, bounded AppKit toolbar/window-layout exception diagnostics
  before forwarding the exception to AppKit. This collects evidence; it does
  not claim to fix or recover from the original intermittent layout failure.
- Recognize Codex question prompts followed by complete weekly-usage warnings,
  without rearming dismissed questions when only the warning changes.
- Add iOS window/file tab reordering and an optional image confirmation sheet,
  off by default. Preserve selection and upload target identity, save local
  file-tab order and show failed uploads for manual retry.
- Release validation: the bounded serial Swift regression passed with 3,486
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. The first run stalled in the existing process-provenance probe;
  the complete identical-scope rerun passed. Both boundary checks, 63 publisher/COS
  tests, 22 bundled-skill tests, the website build, signed Mac Release build and
  arm64 iOS Simulator build passed. Isolated signed-App acceptance passed 21
  external-application checks and both AppKit diagnostic scenarios; native
  activation/URL core tests also passed. SwiftFormat reports findings in four
  files, including the new banner line following existing indentation; a clean
  whole-file formatting pass is not claimed. Theme UI, real third-party app
  handoff and full iOS UI acceptance were not rerun in this release workflow.
- Distribution: Mac build 12 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.78 — App-wide debug mode and quieter voice input

- Add a device-local Debug Mode setting on Mac and iOS, off by default. Keep
  it in the application's general diagnostics settings rather than the voice
  settings; voice completion feedback is currently its only consumer.
- Successful voice insertion closes its feedback strip without completion or
  correction notices by default. Debug Mode retains those notices and copyable
  transcript-review evidence. Recording previews and permission, recording and
  insertion errors remain visible regardless of the setting.
- Release validation: the bounded serial Swift regression passed with 3,462
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Voice delivery tests cover Debug Mode on and off. Both boundary
  checks, 63 publisher/COS tests, 22 bundled-skill tests, the website build,
  signed Mac Release build and arm64 iOS Simulator build passed. The six changed
  Swift files have no formatting findings on changed lines; one pre-existing
  whole-file SwiftFormat finding remains. Interactive microphone and settings
  UI acceptance were not rerun in this release workflow.
- Distribution: Mac build 11 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.77 — Compact permission-mode icons

- Show permission modes as compact icons on Mac and iOS for both Codex and
  Claude Code, including session lists, terminal status bars and session details.
  Keep mode-specific colors and the red bypass warning; retain mode names in
  accessibility labels and Mac hover help.
- Release validation: the bounded serial Swift regression passed with 3,462
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Permission-mode presentation tests, both boundary checks, 63
  publisher/COS tests, 22 bundled-skill tests, the website build, signed Mac
  Release build and arm64 iOS Simulator build passed. The changed Swift file
  passes SwiftFormat. Full UI and screen-reader acceptance were not rerun in
  this release workflow.
- Distribution: Mac build 10 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.76 — Workspace recovery, browser extensions and faster local files

- Restore saved tmux topology, directories, main/detached window layouts,
  Files/Git selections and unsent drafts. Optionally resume verified Codex and
  Claude conversations; offer layout-only and disabled recovery modes. Preserve
  private Mac Viewer/iOS presentation across Host reconstruction, and reject
  delayed input or commands aimed at replaced terminals. Real OS reboot/login
  and physical display-removal acceptance remain explicitly deferred.
- Manage Host browser extensions from Mac and iOS: preview permissions, import
  ZIP/verified CRX3 packages, install from the Chrome Web Store, update, enable,
  disable and remove extensions. Use native extension-compatible windows and
  separately granted Viewer control. Compatibility remains extension-specific;
  native messaging and cross-machine acceptance are not established.
- Keep Codex question checks stable through terminal redraws, scope session
  worktree details to terminal tabs, route notifications to the owning window,
  and forward Command-C to Codex selections.
- Improve voice capture, correction cancellation and transcript fidelity. Load
  browser guidance at Agent session start and prioritize the Agent iOS skill
  when operating owned simulators. Bundle Codex plugin 1.1.11 and Claude Code
  plugin 1.3.12.
- Speed up local file previews and directory paging while preserving remote
  file behavior.
- Release validation: the bounded serial Swift regression passed with 3,462
  tests reported and nine opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Update shell-integration test fixtures for the guarded tmux
  creation identity and input command format. Both boundary checks, 63
  publisher/COS tests, 22 bundled-skill tests, the website build, signed Mac
  Release build and arm64 iOS Simulator build passed. All 33 bundled plugin
  source files match the source checkout. Existing isolated browser-extension
  and workspace-recovery acceptance is recorded in their implementation docs;
  this release workflow did not repeat those UI runs or hardware acceptance.
  SwiftFormat still reports findings in 35 of the 258 Swift files changed since
  3.0.75, including 23 changed-line findings; the updated fixture lines pass
  scoped lint. No full formatting pass is claimed.
- Distribution: Mac build 9 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.75 — Click-to-fit Mac terminals and reliable file-link guidance

- After resizing a Mac terminal viewport, an ordinary content click fits its
  owned tmux window once. Record the viewport baseline only after each target
  succeeds, so failed and unattempted split targets remain retryable. Preserve
  selection, links, application mouse reporting, voice holds and IME input;
  cancel delayed clicks when input, focus or presentation changes.
- Supply the shared file-link output guidance through Codex and Claude Code
  SessionStart hooks, including resume, clear, compact and fork. Keep lifecycle
  forwarding unchanged and omit unavailable or malformed guidance silently.
  Bundle Codex plugin 1.1.9 and Claude Code plugin 1.3.10.
- Document the proposed workspace recovery behavior after a computer reboot.
  This is a design record; reboot recovery is not implemented by this release.
- Release validation: the bounded serial Swift regression passed with 3,176
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 63 publisher/COS tests, 21 bundled-skill
  and hook tests, the website build, signed Mac Release build and arm64 iOS
  Simulator build passed. The Mac bundle's plugin versions, hooks and file-link
  guidance match the source. Native terminal-click and Fit completion regressions
  are included in the Swift suite. SwiftFormat has no findings on changed lines
  across 11 Swift files; existing whole-file findings remain. Full detached-window
  E2E, paired-device and real-agent file-reference
  adherence acceptance were not run in this release workflow.
- Distribution: Mac build 8 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.74 — Mac workbench gestures and compact worktree status

- Show compact pending, merged and unavailable worktree status controls in Mac
  and iOS session lists. Compare each repository against its unique local main
  or master branch; ambiguous bases remain unavailable. Preserve older Viewer
  compatibility and make the automatic-order reset button easier to use.
- Switch Mac workbench tabs with horizontal two-finger trackpad swipes, using
  the split where the gesture began. Switch once per completed gesture while
  preserving vertical scrolling, modified scrolling and tab-strip scrolling.
- Restore native double-click behavior in empty titlebar areas for main and
  detached workbenches, respecting macOS window-action preferences.
- Reject drops from a different Host or session with an inline explanation,
  consuming the drop so it cannot accidentally tear the tab into a new window.
- Release validation: the bounded serial Swift regression passed with 3,168
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. All 19 changed Swift files pass SwiftFormat. Both boundary
  checks, 63 publisher/COS tests, the website build, signed Mac Release and arm64
  iOS Simulator builds, and native worktree-status, tab-drop and titlebar UI
  fixtures passed. Native swipe-routing regressions are included in the Swift
  suite. Physical trackpad and paired-device acceptance were not run in this
  release workflow.
- Distribution: Mac build 7 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.73 — Shared pane tabs, worktree status and clearer voice correction

- Reuse Host-owned Files tabs across clients while preserving private navigation,
  selection and layouts, including iOS workspace restoration. Keep human and
  Agent browser defaults separate; Agent `open` reuses its pane's primary page,
  preserves identical-URL page state, and supports explicit extras with `--new`.
- Show worktree commits pending merge into local `main` in Mac and iOS sidebars,
  with a complete repository worktree list and explicit unavailable states.
  Host-scoped, additive snapshots preserve compatibility with older peers.
- Add Mac terminal-link shortcuts: Command-click opens on the source Host and
  Option-click opens in this Mac's default browser without changing preferences.
  Show the shortcuts in the destination picker.
- Explain voice-correction readiness in settings and show when inserted text
  remains an uncorrected transcription, preserving focus and one-shot delivery.
- Bundle updated browser guidance: Codex plugin 1.1.8 and Claude Code plugin 1.3.9.
- Release validation: the bounded serial Swift regression passed with 3,151
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 63 publisher/COS tests, the website build,
  signed Mac Release and arm64 iOS Simulator builds, native worktree/voice UI tests
  and browser CLI/ownership tests passed. Both browser engines passed pane-default
  acceptance in a private, signed App with fixture owners and mock Keychain,
  including normal Host exit.
  SwiftFormat has no findings on changed lines across 65 Swift files; existing
  whole-file findings remain. Real-agent, paired-device and microphone/correction
  quality acceptance were not run in this release workflow.
- Distribution: Mac build 6 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.72 — Mixed-language voice correction and consistent input controls

- Merge `macinput`: improve Chinese/English speech correction with common Git
  vocabulary while preserving ordinary Chinese, explicit branch names, negations
  and existing draft text. Keep complete utterances and response reserves within
  legacy correction budgets; add mixed-language and intent-preservation fixtures.
- Align built-in iOS first-row input buttons to a shared 44-point width at the
  default text size, scaling with Dynamic Type. Recording and loading states keep
  that width; custom buttons remain content-sized.
- Release validation: the bounded serial Swift regression passed with 3,113
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 63 publisher/COS tests, website build,
  signed Mac Release build and arm64 iOS Simulator build passed. All 13 changed
  Swift files pass SwiftFormat. UIKit-only layout tests, real speech-recognition
  and correction-quality benchmarks, and physical iPhone acceptance were not run.
- Distribution: Mac build 5 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.71 — Reopen the keyboard when tapping an iOS draft

- Merge `ux`: in iOS Bottom Bar mode, tapping existing draft text opens the
  keyboard while preserving cursor navigation or native TUI clicking. Repeated
  taps keep it open, and tapping again after hiding it resumes editing.
- Recognize bounded multiline drafts without treating terminal output or
  unrelated TUI menus as input. Preserve empty-prompt keyboard toggling,
  selection gestures and composition guards.
- Release validation: the bounded serial Swift regression passed with 3,108
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 63 publisher/COS tests, website build,
  Mac Debug build and arm64 iOS Simulator build passed. SwiftFormat has no
  findings on changed lines; existing findings outside those ranges remain.
  UIKit-only interaction tests and physical iPhone gesture acceptance were not
  run in this Mac release workflow.
- Distribution: Mac build 4 through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion.

## 3.0.70 — Hold-to-talk input and session order controls

- Merge `ux`: add Restore Automatic Order beside the new-session button in
  Mac Local and remote Host headers, matching iOS. Keep the context-menu action
  and disable restoration when the section has no saved manual order.
- Support hold to talk on Mac Local and Viewer terminals: hold the microphone
  or a recognized blank prompt cell for 350 ms, then release to insert the final
  text without Return. Preserve short clicks and selection drags; cancel a
  pending recording when released during permission preparation. Align the
  wider microphone with the other 32-point quick-action buttons.
- Move iOS image input into the bottom Attachments menu. In Bottom Bar mode,
  tapping a known empty live prompt toggles the keyboard without sending input;
  preserve draft cursor placement, IME composition and selection gestures.
- Keep distributed build numbers increasing across marketing versions; this
  release uses build 3. Document the iOS synchronization requirement.
- Release validation: the bounded serial Swift regression passed with 3,107
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 63 publisher/COS tests, website build,
  Mac Debug build, arm64 iOS Simulator build and the isolated native voice-input
  interaction test passed. SwiftFormat has no findings on changed lines;
  whole-file findings outside the changed ranges remain.
- Distribution: Mac package through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion. Real
  microphone/permission and iPhone gesture acceptance remain separate from
  these automated checks; this release does not install iOS.

## 3.0.69 — Inline voice previews and unified Mac shortcuts

- Merge `macinput`: share context snapshots and one-shot voice delivery across
  Mac and iOS. Show a compact inline preview without resizing the terminal or
  opening a popover; insert the final text once, without Return. Cancel stale
  recordings on input edits, IME composition, target changes or scoped Escape.
  Keep correction fallback and stage diagnostics explicit.
- Unify extended Mac shortcuts under Command-Option. Navigate all tab types in
  the focused split and switch sidebar sessions with the arrow keys; remove
  redundant terminal-only navigation bindings.
- Track Codex question identity through Host and Viewer updates, preserving
  notifications that arrive during a stale pane refresh. Add refusal diagnostics
  and preserve Codex plugin reinstall diagnostics.
- Merge `feature-bug`: simulator Viewers annotate the frame already displayed,
  freezing its image and recipient without waiting for another screenshot.
  Resume preview polling after cancellation or capture failure.
- Release validation: the bounded serial Swift regression passed with 3,098
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 63 publisher/COS tests, website build,
  Mac Debug build, arm64 iOS Simulator build and the isolated native voice-preview
  interaction test passed. All 37 Swift files in the voice-input merge pass
  SwiftFormat.
- Distribution: Mac package through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion. Real
  microphone/permission, recognition-quality and paired-device simulator
  annotation acceptance remain separate; this release does not install iOS.

## 3.0.68 — Reliable question expansion and consistent session activity

- Acknowledge guarded Codex question expansion before deduplicating it. Failed
  attempts can retry on later terminal events; successful attempts stay closed
  after Escape. Preserve Host input ordering, report refusal reasons, and gate
  remote acknowledgement support on the Host capability.
- Merge `ux`: use the same representative agent state across clients and order
  idle sessions by their latest task activity. Share Host activity timestamps
  with Viewers without treating session viewing as new task activity.
- Preserve pending automatic terminal Fit across reconnects and request one Fit
  when the owning window or iOS app returns to the foreground. Check live tmux
  dimensions before skipping an unchanged size, and preserve detached ownership.
- Release validation: the bounded serial Swift regression passed with 3,091
  tests reported and five opt-in probes skipped; Apple Intelligence evaluations
  were excluded. Both boundary checks, 63 publisher/COS tests, the website build,
  Mac Debug build and arm64 iOS Simulator build passed. SwiftFormat has no
  findings on changed lines; existing whole-file findings remain.
- Distribution: Mac package through COS, with signature, source metadata and
  complete public-download integrity checks before installer promotion. iOS
  changes require a separate build/install; device UI acceptance remains pending.

## 3.0.67 — Compact iOS session order controls

- Merge `ux`: move Restore Automatic Order beside the new-session button in
  each iOS Host header. Remove the separate ordering row and strategy text,
  keep both controls at 44-point hit targets, and preserve the reset button's
  accessibility label and disabled state when no manual order is saved.
- Release validation: the bounded serial Swift regression passed with 3,069
  tests reported and five opt-in probes skipped. Apple Intelligence evaluations
  were excluded because the model is unavailable on this Mac. Both boundary
  checks, 63 publisher/COS tests, the website build, Mac Debug build and arm64
  iOS Simulator build passed. SwiftFormat passes for the changed range;
  existing findings elsewhere in the file remain.
- Distribution: publish the Mac package through COS with signature, source
  metadata and complete public-download integrity checks, then install the
  matching iOS release on the paired iPhone. On-device layout and accessibility
  acceptance remain separate from build, signing and installation checks.

## 3.0.66 — Mac workspace shortcuts and iOS terminal interactions

- Add common Mac shortcuts for new sessions and terminals, session search,
  focused-side tab navigation and closing, voice input, and terminal font size.
  Keep new-terminal working directories tied to the focused Files/Git context,
  including right-side Files and layouts with moved or detached terminals.
- Merge `ux`: prioritize active iOS sessions in automatic sorting, expose the
  automatic-order reset, and paste clipboard images through the existing
  terminal attachment preview and confirmation flow.
- Merge `feature-bug`: use a consistent iOS terminal link destination sheet
  for Host/device browsing and copying, preserving input suspension until
  dismissal and preventing duplicate presentation.
- Shortcut validation before merge: Mac Debug build, focused Swift tests and
  four isolated Mac E2E scenarios (251 steps) passed. Live remote shortcuts
  and microphone capture remain unverified. After merge, 38 focused tests,
  both boundary checks, 63 publisher/COS tests and the website build passed.
- The bounded serial Swift regression passed with 3,069 tests reported and
  five opt-in probes skipped. Apple Intelligence evaluations were excluded
  because the model is unavailable on this Mac. The merged Mac Debug and arm64
  iOS Simulator builds passed.
- iOS image-paste, link-sheet and keyboard behavior still need physical-device
  UI acceptance; build and installation checks do not establish that coverage.
- Distribution: Mac package through COS; signature, source metadata and public
  download integrity must pass before installer promotion. Install the same
  release on the paired iPhone after Mac publication succeeds.

## 3.0.65 — Simulator screenshot annotations

- Merge `feature-bug` and add in-place screenshot annotation to Mac Host,
  Mac Viewer and iOS Viewer simulator tabs. Capture a bounded, fresh preview,
  mark it with rectangles, arrows or freehand drawing, and add it to the
  selected Agent's input without submitting the prompt.
- Preserve simulator control ownership and native rendering during annotation.
  Suppress input only in the editing Host view, pause only the editing Viewer's
  preview polling, and reject stale captures after source changes or cancellation.
  Reuse image delivery and iOS terminal handoff without duplicating attachments.
- Release validation: the bounded serial Swift regression passed with 3,059
  tests reported and five opt-in probes skipped. Apple Intelligence evaluations
  were excluded because the model is unavailable on this Mac. Both boundary
  checks, 63 publisher/COS tests, website build, Mac Debug build and arm64 iOS
  Simulator build passed. The conflict-resolution file passes SwiftFormat;
  imported files retain existing whole-file formatting findings.
- Native focus/input and capture/routing regressions use isolated test windows
  and injected simulator I/O. Real Host / paired Mac Viewer / iPhone annotation
  and delivery acceptance remains pending; SDK compilation does not establish it.
- Distribution: Mac package through COS, with signature, source metadata and
  public-download integrity verified before installer promotion. iOS changes
  require a separate iOS build/install.

## 3.0.64 — Session directory creation and Codex question notifications

- Add New Folder to the Mac local and remote New Session directory browsers.
  Create inside the selected Host directory, preserve capability checks for
  older Hosts, and enter the new folder without starting a session.
- Rename the agent-history list to Recent Directories on Mac and iOS, explain
  that selecting a directory starts a new session, and show its last-used time.
  Align the existing session-picker UI tests with the updated labels.
- Notify when Codex asks synchronous or asynchronous questions, independently
  of terminal focus. Deduplicate tool calls per session, include a bounded
  preview and preserve agent state and existing structured response forms.
  The shared iOS source also enables foreground question alerts; it requires
  a separate iOS build/install.
- Release validation: the bounded serial Swift regression passed with 3,049
  tests reported and five opt-in probes skipped. Apple Intelligence evaluations
  were excluded because the model is unavailable on this Mac. Both boundary
  checks, 63 publisher/COS tests and the website build passed.
- Validation during merge: 62 focused Swift tests, Mac Debug and arm64 iOS
  Simulator builds, and the isolated Mac Empty State New Session scenario
  passed. Mac directory-search UI acceptance failed while the injected query
  remained in Chinese IME composition; that scenario is not counted as passing.
  Imported Swift sources retain existing formatting findings and the formatter's
  MainView `redundantSelf` parser failure; the five adjusted E2E files pass lint.
- Distribution: Mac package through COS, with source metadata, signature and
  public-download integrity verified by the publisher before installer promotion.

## 3.0.63 — Detached workspaces, voice input and direct COS distribution

- Merge the `ux` and `macinput` work into the Mac release. Detach terminal tabs
  into native windows and combine compatible tabs into independent workspaces,
  preserving terminal ownership, pane input routing and file/browser selection.
- Fit terminals once when entering their tabs or returning from Files/browser
  content, including detached workspaces. Keep passive resizing and snapshot
  updates from repeatedly changing tmux dimensions.
- Add contextual Mac voice input with the shared iOS recognition/correction core,
  bounded context, explicit cancellation and insertion without sending. Improve
  agent command drafts, plugin reinstallation and paused video annotations.
- Include the previously merged narrow status-bar layout fixes, session ordering,
  browser reconnection and Host simulator reuse/read-only Viewer previews.
- Publish packages and the installer directly from the Mac to COS. Verify the
  complete public package before updating the installer under a publication lock;
  retain immutable packages, installer backups and guarded rollback.
- Validation: the bounded serial Swift regression passed with 3,040 tests
  reported and five opt-in probes skipped; Apple Intelligence evaluations were
  excluded because the model is unavailable on this Mac. Both boundary checks,
  196 repository script tests, 63 publisher/COS tests, the website build and the
  Mac Debug build passed. The isolated local detached-window scenario passed
  all 33 steps after fixing its missing window-opening setup. Remote Viewer UI
  acceptance stopped during two-instance pairing setup and remains unverified.
  Broad SwiftFormat lint still reports existing style findings in the merged
  branches; the conflict-resolution and integration files pass their focused
  check (excluding the formatter's `redundantSelf` parser failure).
  The iOS arm64 Simulator build also passed. Final Release packaging and public
  download integrity are verified by the Mac publisher before installer promotion.
- Distribution: Mac package only. Shared iOS changes require a separate iOS
  release/install; this publication does not deploy Relay or replace the running
  local app.

## 3.0.62 — Visible session status in the Mac menu bar

- Keep local and remote session status icons visible in the menu bar dropdown
  on macOS 27, including the accent-colored needs-attention indicator. Explicitly
  preserve icon-and-title labels instead of accepting the system's hidden-image
  default.
- iOS source adds a show/hide control for the saved voice correction API key.
  Keep the key in Keychain, retain unsaved edits, and hide it when switching
  providers, leaving settings, or backgrounding the app.
- Validation: the bounded serial Swift regression passed with 2,862 tests
  reported and four opt-in probes skipped; Apple Intelligence evaluations were
  excluded because the model is unavailable on this Mac. Both boundary checks,
  195 script tests, 30 publisher tests and the website build passed. The menu
  fix passed 35 focused session-state tests, native menu image-visibility checks
  and a Mac Release build during feature acceptance. The iOS settings change
  passed three Simulator tests during feature acceptance and a fresh iOS
  Simulator build for this release.
- Distribution: Mac package only through the existing private channel. The
  iOS settings change requires a separate iOS build/install.

## 3.0.61 — Worktree sessions, file annotations and agent iOS tools

- Add a new-branch worktree option to Start in Directory, with branch name,
  destination and source HEAD preview. Reuse Fork's validation and explicit
  confirmation for uncommitted changes. Keep subdirectory selection and start
  the selected agent in the new worktree; gate remote use by Host capability.
- Annotate supported file previews in place and attach the result to the
  corresponding agent input. Capture the visible preview, including the paused
  video frame, and preserve the annotation during terminal handoff. Accept
  trailing slashes in explicit repository directory links.
- Add local, Codex-owned iOS Simulator tabs and the `ctrlx ios` CLI / agent-ios
  skill: native display, input and accessibility, app and device lifecycle,
  environment settings, optional service profiles, recording and basic pinch.
  Keep device ownership and human takeover explicit. Physical iPhones and remote
  simulator control are not supported; Xcode and an installed runtime are needed.
- Extend worktree-local cleanup to explicitly completed build artifacts and
  document task-based browser tab reuse.
- Validation: the bounded serial Swift regression passed with 2,862 tests
  reported and four opt-in probes skipped; Apple Intelligence evaluations were
  excluded because the model is unavailable on this Mac. Fixed missing simulator
  dependency injection in settings tests; initial Sidecar and video-capture
  failures passed focused and full reruns. Both boundary checks, 195 script tests,
  30 publisher tests, website build, Mac Release build and iOS Simulator compile
  passed. The new worktree form also passed isolated UI interaction checks.
- Distribution: Mac package only through the existing private channel. The
  simulator's existing local acceptance evidence is retained; cross-Mac and
  multi-Xcode compatibility remain unverified. No Relay deployment, local Mac
  replacement or iPhone installation is included.

## 3.0.61 (macinput build) — Detached Mac windows, contextual voice and preview annotations

- Drag Mac terminal Window tabs out of their tab strip into independent native
  windows, including within the same screen. Keep one terminal presentation per
  client, reuse the main window's Fit control and route Files, Fork and links to
  the captured source pane. Closing a detached window returns its presentation
  without terminating the tmux Window.
- Add Mac voice input using the same contextual recognition and correction core
  as iOS. Bound context and correction work, preserve the captured input target,
  and insert without sending. Clicking the microphone again stops and inserts;
  cancelling the preview discards the recording explicitly.
- Keep parameter-requiring Codex and Claude Code `/goal` shortcuts in the input
  field for completion instead of sending Enter. Check installed Agent-side
  CtrlX plugin versions on Mac startup and provide per-configuration reinstall
  controls with a reminder to restart Agent sessions.
- Annotate supported file previews in place and attach the captured image to
  the source Agent, including image, PDF, Office and paused video previews.
  Reject unavailable or protected captures instead of attaching a blank image.
  Accept a trailing slash in explicit repository directory references.
- Add bounded download-cache maintenance on startup and foreground activation,
  protecting active previews and transfers. Enforce size and free-space limits;
  stream video without keeping an application-owned full-file download.
- Include Codex-owned local iOS Simulator tabs and the `ctrlx ios` CLI/skill,
  with input, observation, bounded recording, pinch and explicit storage actions.
  Simulator display and input retain their documented Xcode/runtime limits;
  this is not physical-iPhone or remote-Viewer simulator control. Bundle Codex
  plugin 1.1.6 and Claude Code plugin 1.3.7.
- Distribution: Mac package only, Apple Development signed and not notarized.
  No Relay deployment or local Mac/iPhone installation. iOS UI changes require
  a separate install; deferred device, multi-display and cross-Mac acceptance
  remain listed in the product TODO and simulator design.

## 3.0.60 — Explicit repository links and pane-bound Host browsers

- Reuse each terminal Window's linked Files tab instead of opening another tab
  for each clicked file. Replace automatic path detection with explicit
  `<repo:relative/path>` references, resolved against the current agent worktree
  and checked on the Host. Ordinary paths, file URLs and slash commands no longer
  become Files links; repository references avoid disclosing absolute paths.
- Move Open Browser to Window actions. In-app web links open/reuse the source
  pane's Chromium page on the Host, including from Viewers; the system-browser
  choice still opens on the operating device. Preserve existing local WebKit
  tabs and keep human pages separate from agent-owned pages.
- Normalize equivalent browser URLs, reject embedded credentials explicitly,
  respect Viewer control leases and preserve intervening Git/Files selections
  when an asynchronous browser open completes.
- Guide agent webpage interaction through the shared CtrlX browser skill by
  default while honoring explicit external-browser choices. Do not silently
  switch tools on failure. Add native Claude Code caller discovery alongside
  Codex, preserving process-instance ownership and nested-agent isolation.
  Bundle Codex plugin 1.1.4 and Claude Code plugin 1.3.5.
- Validation: bounded Swift regression (2,688 tests reported, two opt-in probes
  skipped; Apple Intelligence evaluation suite excluded), 189 script tests,
  30 publisher tests, browser CLI checks, both boundary checks, website build,
  and signed iOS device-target build passed. No device UI acceptance in this run.
- Distribution: Mac package only, using cloud-side full HTTPS artifact checking
  plus a bounded client download probe. No Relay deployment or local Mac/iPhone
  installation. Updated iOS behavior requires a separate install; automatic
  skill selection and the new cross-device UI flows still need live acceptance.

## 3.0.59 — Worktree-local build, install and cleanup workflows

- Add a unified local Mac/iOS installer that builds, signs, installs and launches
  through the existing platform scripts. App-only builds avoid unnecessary
  DMG/IPA creation; standalone packaging still produces distributable artifacts.
- Validate reusable signed Apps against their recorded build identity. Stage
  package replacements transactionally and retain local Mac rollback backups.
- Serialize managed builds, tests, installations and cleanup within each
  worktree. Lock installation destinations across worktrees without sweeping
  another worktree's caches or touching simulator state.
- Keep incremental caches by default. Prune completed verification copies and
  install backups with explicit completion records; preserve unmarked or failed
  runs. Optional space-saving cleanup runs only after successful workflows.
- Preserve zero-argument packaging on macOS's system Bash when entering the
  worktree lock, alongside app-only and space-saving options.
- Validation: 189 script tests, 9 worktree regressions, 19 publisher tests,
  brand/technical boundaries and the website build passed. Re-ran 2,705 Swift
  tests using existing products for unchanged Swift sources, excluding the
  unavailable Apple Intelligence evaluation suite. The first Xcode build-settings
  check timed out; the complete script suite passed on rerun.
- Distribution: Mac package only. No Relay deployment, iPhone installation or
  replacement of the local running Mac app; application behavior is unchanged.

## 3.0.58 — Wrapped file links and browser annotation handoff

- Recognize enclosed, word-wrapped filename tails when they cannot fit in the
  preceding row's remaining cells, including Chinese video paths that leave
  six columns unused. Both rows target the complete file; truncated paths,
  independent paths and web URLs retain their existing safeguards.
- Bundle the new `file-links` Skill for Claude Code (plugin 1.3.3) and Codex
  (plugin 1.1.2): short Markdown labels with complete absolute Host targets,
  without manual wrapping or truncation. Keep visible-text compatibility because
  agent terminal renderers do not guarantee explicit file hyperlink metadata.
  Update the installed agent plugin and begin a new session to discover the Skill.
- Keep browser annotations visible while the iOS destination terminal prepares,
  then reveal the ready terminal without a second subscription. Cancellation,
  disconnects and navigation failures preserve the acknowledged attachment;
  retrying Open Agent does not submit the same screenshot again.
- Refresh architecture and contributor documentation for development by
  different AI agents. Distinguish current contracts from historical plans.
- Distribution: Mac package only. No Relay deployment, iPhone installation or
  replacement of the local running Mac app. The iOS handoff requires a separate
  iPhone build/install and physical-device acceptance.

## 3.0.57 — Reliable terminal file links and iOS window swipes

- Separate Chinese prose punctuation from terminal file paths and reject
  ambiguous slash commands, ordinary slash-separated words and visibly
  truncated paths. Do not expose hard-wrapped file URI fragments as independent
  links; join enclosed continuations before checking split ellipses. Explicit
  file hyperlink targets remain authoritative, including shortened labels.
- All three clients share the recognition code and still validate files only
  on activation against the source Host. Update each viewing client to receive
  these recognition fixes; no wire protocol or Relay update is needed.
- iOS swipes now move left to the next Window and right to the previous Window,
  without wrapping at either end. Native gesture handling preserves terminal
  input and scrolling; physical-device swipe acceptance has passed.
- Validation: 82 focused file-link, viewport, URL and Files-workspace tests
  passed, including the reported 21-column hard-wrap case. The release regression
  passed 2,690 serial Swift tests, excluding two unavailable Apple Intelligence
  evaluations. Brand/technical boundaries, 131 script tests, 19 publisher tests
  and the website build passed. Updated recognition still needs physical-device
  acceptance after installation.
- Distribution: Mac package release plus a separately signed local iPhone
  installation. No Relay deployment or local Mac App replacement.

## 3.0.56 — Linked files and interactive browser workflows

- Open underlined terminal file paths directly in the source session's Files
  tabs on Mac Host, Mac Viewer and iOS. Reuse existing directory tabs, resolve
  relative paths on the Host, and preserve web-link precedence, wrapped/CJK
  text and decoded filenames. File checks happen on activation, not hover.
- Add folder creation and file uploads to Files on all clients. Upload from
  coordinated file snapshots, show progress/cancellation, verify bounded chunks
  and publish atomically without overwriting existing files. Remote uploads
  require updated Host and Viewer capabilities; the Relay remains unchanged.
- Improve Viewer browser clarity with display-size/scale-aware, bounded JPEGs
  while retaining Host geometry, remote-click accuracy and legacy peer support.
  Full adaptive quality requires updated Host and Viewer builds.
- Annotate browser screenshots in place and attach them to the corresponding
  Agent input without auto-submission. Resume the latest remote frame after
  annotation ends; preserve recipient identity and control-lease checks.
- Recognize additional textual/symbolic Shift+Left Codex question footers and
  recover idle Codex Fork identity from the active process's rollout files.
- iOS source also adds next-Window right swipes and clarifies custom-button
  auto-send versus insert-only behavior. Those changes need a separate iOS
  installation; physical swipe acceptance is still pending.
- Validation: 2,667 serial Swift tests passed; two unavailable Apple Intelligence
  evaluations were excluded. Brand/technical boundaries, website build, 131
  script tests, 19 publisher tests, 13 installer tests and native browser image
  geometry/budget tests passed. The iOS compile and UIKit test-source typecheck
  passed; these do not replace physical-device gesture acceptance.
- Release scope: Mac package only from this linked worktree. No Relay
  deployment, iOS publication or local App replacement.

## 3.0.55 — Stable Host browser capture and accurate remote clicks

- Capture the existing Host browser surface without CDP clip/scale, avoiding
  transient renderer resizing while Mac/iOS Viewers watch. Resize/compress the
  bounded JPEG on a CEF worker, coalesce same-page capture requests and wait for
  image workers during shutdown. Existing control leases and input remain intact.
- Return CSS dimensions for the complete captured image, including scrollbars,
  using the physical/CSS viewport ratio and pinch scale before downscaling.
  This fixes Viewer click offsets without changing the wire protocol or UI.
- Validation: image bounds/geometry tests, 15 isolated native browser checkpoints,
  18 managed-engine checkpoints, 23 targeted Swift tests and signed native builds
  passed. The screenshot-position regression fails against the previous capture
  runtime and passes with both scrollbars, browser zoom, pinch zoom and Fit.
  Evidence and pending physical-device/WAN acceptance remain in `docs/v3.0.52/`.
  The cached serial release regression passed 2,587 Swift tests; two unavailable
  Apple Intelligence evaluations were excluded. Brand/technical boundaries,
  website build, 131 script tests, 19 publisher tests and 13 installer tests passed.
- Release scope: Mac package only from this linked worktree. Update the Host Mac
  for these fixes; existing Mac/iOS Viewers and the Relay need no update. No Relay
  deployment, iOS publication or local App replacement.

## 3.0.54 — Codex question footer and shell-wrapper compatibility

- Recognize the no-plus `shift← to answer` footer observed in Codex 0.160.0,
  alongside the existing spaced/compact hints and optional elapsed time.
  Mac Host, Mac Viewer and iOS share the same narrow live-screen parser.
- Verify the actual Codex process when tmux reports its telemetry shell wrapper,
  using the existing process scanner with a fresh snapshot. Recheck the live
  composer after inspection; retain draft/cursor/copy-mode guards and Host-wide
  queue-count deduplication. Duplicate counts do not repeat the process scan,
  and no background polling is added.
- Validation: 66 targeted Swift tests passed for footer parsing, native Mac
  snapshots, iOS scheduling, Host guards, process reconciliation and input FIFO.
  The release run exercised 2,587 Swift tests; existing cache-TTL, ephemeral-port
  boundary and tmux refresh timing failures passed isolated reruns. Two unavailable
  Apple Intelligence evaluations were excluded. Brand/technical boundaries,
  website build, 131 script tests, 19 publisher tests and 13 installer tests passed.
  Physical auto-expansion acceptance remains pending an updated installation.
- Release scope: Mac package only from this linked worktree. Update both Host
  and viewing Macs for the new footer; iOS requires a separately updated build.
  No Relay deployment, iOS publication or local App replacement.

## 3.0.53 — Reliable Mac sidebar selection after context menus

- Preserve native sidebar selection for local and remote sessions so cancelling
  a window's Fork submenu does not leave subsequent session clicks unresponsive.
  Scope selection identities to the Host so identical names remain distinct.
- Suppress native selection decoration and retain the existing theme-matched
  highlight controlled by "Highlight selected session in sidebar", default off.
  Keep row buttons, double-click rename, context menus and drag handles unchanged.
- Validation: 61 targeted Swift regressions passed. Isolated production-row UI
  checks passed for light/dark highlight toggles, first-click navigation after
  cancelling a Fork submenu, double-click rename and drag reordering.
  The release regression run and isolated serial Mac rerun passed 2,581 Swift
  tests after a parallel Mac process SIGPIPE; two unavailable Apple Intelligence
  evaluations were excluded. Brand/technical boundaries, website build and
  19 offline publisher tests passed. No iOS source was changed in this release.
- Release scope: Mac package only, published from this linked worktree. No Relay
  deployment, iOS publication or local App replacement.

## 3.0.52 — Viewer browser access and reliable workspace navigation

- Share Host Chromium tabs with Mac and iOS Viewers, including manually opened,
  Agent-owned and popup pages. Keep the Host profile/session, bounded encrypted
  frames and input, explicit control leases and Agent/human handoff. WebKit tabs
  stay local; remote audio, system dialogs and remote DevTools are not included.
  Both Host and Viewer need the updated capability; iOS requires a separate build.
- Discard queued input when browser control is lost, forward Mac hover events,
  and repair split selection after a Host browser tab closes.
- Preserve verified Fork conversation identity while nested Agent helpers run.
- Keep Home browsing responsive without stat-ing mounted child directories, and
  restore dot-prefix and macOS system-hidden filtering before pagination.
- Treat cancelled/obsolete Viewer layout updates as normal window-switch flow,
  while still reporting current disconnects, timeouts and Host rejections.
- Validation: 2,576 Swift tests passed across the full run and serial Mac rerun
  after loaded-run timing failures; two unavailable Apple Intelligence evaluations
  were excluded. Brand/technical boundaries, website build, 131 script tests and
  19 publisher tests passed. Native remote-browser and managed-engine evidence,
  remaining expanded-engine failure, physical Viewer/iPhone UI acceptance and
  throttled WAN measurements are recorded in `docs/v3.0.52/`.
- Release scope: Mac package only, published from this linked worktree. No Relay
  deployment, iOS publication or local App replacement.

## 3.0.51 — Responsive directory browsing and ordered terminal delivery

- Enumerate known directory entries without fetching mounted child metadata,
  preventing an unresponsive Home mount from blocking Start in Directory.
  Preserve hidden-folder filtering, path completion, directory links and bounds.
  Explicitly opening an unresponsive mount still depends on the filesystem.
- Admit terminal output to each Viewer's encrypted FIFO before suspending,
  preserving stream order across overlapping Host fan-out calls. The user
  confirmed the duplicate Shell character was resolved after a local Host update.
- Include the iOS quiet-Shell viewport and final native fit-measurement fixes
  in the corresponding source. These require a separately updated iOS app;
  this Mac publication does not update installed iPhone clients.
- Validation: directory/launch/capability and terminal-stream regressions passed.
  The affected Mac's real Home listing returned 14 folders in 13.5 ms. Mac and
  iOS Release compilation passed; iOS native first-frame/keyboard acceptance
  remains pending because the package scheme lacks an iOS test host.
  The full Swift regression run passed after a serial Mac-suite rerun for a
  process-cache assertion affected by parallel scheduling; two unavailable Apple
  Intelligence evaluations were excluded. Brand/technical boundaries, website
  build, 131 script tests and 19 publisher tests passed.
- Release scope: publish the Mac package on Qcloud from this linked worktree.
  No Relay deployment, iOS publication or local App replacement.

## 3.0.50 — Reliable Mac session reordering and terminal table rendering

- Fix Mac local and remote session drag reordering with a dedicated native drag
  handle and explicit insertion feedback. Save once on release, reject drops
  outside the source group, and preserve selection, rename and context menus.
- Pin the published SwiftTerm correction for partial wide-character overwrites
  and continuation attributes, removing white rectangles in sparse table updates.
  The rendering fix requires an updated display client, including a separate
  iOS build for iPhone users; no Relay deployment is needed.
- Keep the Mac New Session directory form inside its popover with explicit
  padding, sufficient width and vertically expanding explanatory text.
- Validation: 36 session-order regressions and isolated native mouse interaction
  checks passed. SwiftTerm's 619 buffer/rendering tests and the real terminal
  trace replay passed; iPhone runtime acceptance remains separate.
  The release rerun passed 2,529 Swift tests, excluding two existing Apple
  Intelligence evaluations unavailable on this device. Brand/technical boundaries,
  website build, 131 script tests and 19 publisher tests passed.
- Release scope: publish the Mac package on Qcloud from this linked worktree.
  No Relay deployment, iOS publication or local App replacement.

## 3.0.49 — Host-backed Files tabs, media previews and iOS launch controls

- Add independent Host-backed Files tabs on Mac Host, Mac Viewer and iOS,
  opening at the source terminal's directory and restoring per-session layouts.
  Keep directory/search/preview requests bounded and off keyboard delivery.
- Restore local media previews; preview Office documents on all clients, offer
  Download and Open for other remote files, and stream MP4/MOV video with bounded
  range reads, seeking, and scene-safe pause/cancellation.
- Start iOS videos muted with an explicit sound button. Share audio ownership
  across players and protect voice-input cleanup from deactivating video audio.
- Support manual Mac session ordering and iOS session swipe actions. Scope Files
  and Fork entry points to window tabs and move iOS copy into the More menu.
- Fit newly created iOS sessions/windows and Fork windows to the viewport,
  retaining fit intent until state arrives; expose custom Fork names and use
  neutral New Terminal session names.
- Add custom iOS terminal buttons and Host-directory creation, with a full-height
  directory picker. Keep build caches worktree-local and add idle cleanup.
- Validation: 2,518 Swift tests passed on serial rerun; two existing Apple
  Intelligence evaluations were excluded because this device is not eligible.
  Brand/technical boundaries, website build, 131 script tests and 19 publisher
  tests passed. Ten repeated native-playback regressions passed; signed
  development Mac/iOS packages were installed and launched. Actual iPad
  multi-window audio acceptance remains pending.
- Release scope: publish the Mac package on Qcloud from this linked worktree.
  No Relay deployment, iOS publication or further local App replacement.

## 3.0.48 — Editable quick phrases and iOS session controls

- Edit existing quick phrases on Mac and iOS while preserving their stable
  identifiers, ordering, and cross-device synchronization.
- Promote iOS terminal fit to the window toolbar and keep the bottom terminal
  actions focused on frequently used controls.
- Move iOS Close Session to the session-list context menu. Keep Close Window
  in the window menu, and show running-process warnings before closing a session.
- Validation: 2,387 Swift tests passed across the full run and the serial Mac
  rerun; two existing Apple Intelligence evaluations were excluded. Brand and
  technical boundaries, website build, iOS device build and 19 publisher tests passed.
- Release scope: publish the Mac package on Qcloud. The merged iOS changes were
  installed separately on iPhone Air as a local 3.0.47 build. No Relay deployment
  or local Mac replacement is included.

## 3.0.47 — Fork names, terminal quick actions and neutral iOS session names

- Allow custom Codex and Claude Code Fork names on Mac and iOS. Reuse the
  chosen name for the window and, for worktree forks, the branch and directory;
  reject existing names before creating a worktree.
- Move Mac quick-command and quick-phrase buttons to the focused window's
  status bar. Expand both agents' command catalogs and group destructive
  session actions separately without changing pane dispatch guards.
- Show explicit drag destinations when reordering iOS quick phrases, without
  persisting intermediate hover positions.
- Default iOS New Terminal sessions to `session` instead of `claude`, preserving
  saved custom names and existing project/directory naming.
- Release scope: publish the Mac package on Qcloud and build the signed iOS
  device package. No Relay deployment or local Mac replacement is included.

## 3.0.46 — Fork callback isolation and verified session recovery

- Keep Host and shared Mac/iOS Fork callbacks explicitly on MainActor across
  suspended I/O, correcting the Host crash when Fork is requested from iOS.
- Persist native Codex/Claude conversation UUIDs with the pane, stable window
  and kernel process identity. Restore only a matching live process after a
  Host restart; reject reused processes, ambiguous panes and stale records.
  Legacy sessions need one fresh native Agent event to establish the binding.
- Keep identity writes off live status/notification delivery, serialize
  conversation changes, and preserve native IDs during automatic approvals.
  Unavailable Fork actions now expose their specific reason on Mac and iOS.
- Validation: 2,460 Swift tests passed on serial rerun after a parallel-process
  SIGPIPE interruption; two environment-dependent Apple Intelligence evaluations
  were excluded. Mac and unsigned iOS device-target compilation passed.
  Real-device Fork acceptance remains pending installation of the correction.
- This publication packages Mac only. No Relay deployment, iOS package/install
  or local Mac replacement is performed.

## 3.0.45 — Packaging disk checks and worktree-local storage management

- Check available build-volume space before packaging and warn below 20 GiB.
  Add opt-in `--save-space` to local Mac/iOS packaging, removing only the selected
  platform's compiler intermediates and module/SDK caches after success while
  preserving installable apps, packages and downloaded dependencies.
- Keep incremental compilation by default. Remove packaging indexes, duplicate
  dependency copies and verified public-download copies from completed releases;
  retain publication evidence and preserve failed or active publication downloads.
- Add offline regressions for cleanup boundaries, successful/failed packaging,
  argument handling, disk warnings and primary/linked-worktree isolation.
- Include Relay source changes that bound WebSocket memory, close replaced/stale
  connections, add heartbeat/close deadlines and break the pairing/APNs retain cycle.
  These require a separate Relay deployment to take effect in production.
- Release validation: brand/technical boundaries and 143 offline script tests
  passed; 2,351 Swift tests passed. Two existing Apple Intelligence evaluations
  remain unavailable on this Mac (`deviceNotEligible`), so the full-suite result
  is not all green.
- This publication packages Mac only. No Relay deployment, iOS package/install
  or local Mac replacement is performed.

## 3.0.44 — Native conversation forks, terminal updates and internal naming cleanup

- Add native Codex and Claude Code conversation forks on Mac and iOS, using
  the current directory or a new Git worktree. Keep agent configuration scoped
  to the fork invocation, use the intended shell, and verify worktree ignore rules.
- Add Quick Phrase drag reordering on Mac and iOS. Include iOS terminal-fit,
  dollar-key and ordered clipboard-paste improvements from the merged branch.
- Pin the tested SwiftTerm iOS line-layout cache optimization. Package local iOS
  builds as optimized Release by default, retaining local signing overrides and
  a separate Debug artifact for same-source performance comparisons.
- Rename internal CLI, emoji, plugin-contract, path and E2E symbols to Ctrlx.
  Preserve the public ctrlx command, packaged CtrlXCLI binary, saved editor
  preferences, upstream attribution and third-party licenses.
- Support worktree-local packaging and bounded local artifact retention. Remove
  upstream results-repository defaults; make generated proof-video watch commands
  carry the upload repository and release tag, with offline regressions.
- This publication packages Mac only. iOS changes need a separate signed package
  and installation; no Relay deployment or local Mac replacement is performed.

## 3.0.43 — Manual resume identity and Mac command-panel recovery

- Keep the Mac agent-command button openable while pane identity is unavailable.
  Opening an unidentified local panel requests one fresh process snapshot and
  restores its catalog only for the same Host, pane and input revision.
- Suppress ended sessions by their observed old process IDs rather than the
  entire pane, allowing a new agent launched or resumed between scans to be
  recognized. Include agents that replace the pane shell with `exec`.
- Preserve hook authority, failed-probe state, stable panel identity and stale
  send protections. Background reconciliation remains at ten-second intervals;
  unchanged results do not publish observable state or Viewer snapshots.
- Add process-cache ordering, quick-resume, probe-failure and panel-target
  regressions. All 90 focused checks and 2,271 tests in the full run passed;
  two existing Apple Intelligence evaluations remain unavailable on this Mac
  (`deviceNotEligible`), so the full-suite result is not all green.
- This publication packages Mac only and excludes the separate window-Fork
  feature under development. No Relay deployment, iOS reinstall or SwiftTerm
  dependency update is required.

## 3.0.42 — Agent windows, terminal telemetry and Codex question expansion

- Add New Agent window panels on Mac and iOS with one launch card per enabled
  Host agent. Reuse the Host's launch configuration and working directory;
  capability checks preserve compatibility with older Hosts.
- Add Codex telemetry defaults to manual launches in newly created zsh
  terminals, including resume commands. Preserve explicit telemetry settings,
  user shell configuration and argument forwarding; retain Claude telemetry
  environment support. Existing terminals are not retroactively rewritten.
- Automatically expand recognized Codex queued questions on iOS through the
  existing input queue and Host-side guards. Accept legacy and compact shortcuts
  plus optional elapsed-time suffixes on Mac/iOS; timer ticks do not reopen
  dismissed questions or postpone the stable-screen check.
- Preserve draft, IME, selection, scrolling and multi-viewer safeguards. Add
  shared parser, launch, shell integration, scheduler and Host regressions.
  iPhone Air opening and answering passed manual acceptance with the updated Host.
- Update Host Mac and viewing clients for elapsed-footer compatibility. This
  publication packages Mac only; iOS requires its separate signed package/install.
  No Relay deployment or SwiftTerm dependency update is required.
- Release validation: 1,256 tests passed in the full run; all 1,006 Mac tests
  passed on serial rerun after parallel test-process SIGPIPE interruptions.
  Two existing Apple Intelligence evaluations remain unavailable on this Mac
  (`deviceNotEligible`); this is not an all-green full-suite result. Brand and
  technical boundaries, website/iOS builds and 10 publisher regressions passed.

## 3.0.41 — Configurable Mac New Browser and Codex compatibility

- Add Mac Settings → Browser → New Browser → Engine, defaulting to Chromium
  with WebKit as an option. Apply the device-local choice to explicit New
  Browser actions in both local and Viewer workbenches, without converting
  existing tabs or changing terminal-link routing and agent automation.
- Embed human-created Chromium tabs in the existing session/split layout.
  Share CtrlX's dedicated Chromium profile without granting agent control;
  preserve child-tab routing across session renames and workspace cleanup.
  Chromium tabs remain transient; existing WebKit restoration is unchanged.
- Recognize both legacy and compact Codex queued-question shortcut hints,
  retaining live-composer, input-queue and multi-viewer safeguards.
- Keep agent identity when a Host process probe is temporarily unavailable,
  rather than falsely reporting an agent exit. Include the source changes for
  an always-openable iOS command panel with explicit unavailable-state guidance.
- Add preference, routing, lifecycle, ownership and compatibility regressions.
  This publication packages Mac only; iOS needs a separate package/install.
  No Relay deployment or SwiftTerm update is required.

## 3.0.40 — Avoid redundant terminal drawing during fullscreen scrolling

- Commit completed synchronized frames once, avoiding a second delayed redraw
  of the same content. Preserve first-frame/timeout recovery, stable caret,
  ordinary output, and the Mac Retina correction from 3.0.39.
- Reuse Mac CoreGraphics layout for unchanged lines that move during scrolling.
  Bound the cache to visible lines, validate mutations/columns, and rebuild
  row-dependent image placeholders; retain selection and link safeguards.
- Pin the tested SwiftTerm revision and add native-window/cache regressions.
  Isolated Release measurements show reduced drawing work, not guaranteed
  three-device frame rates or elimination of every downward-scroll stall.
- Update each display client for its rendering fix: local/Viewer Mac and iOS.
  This publication packages Mac only; iOS requires a separate package/install.
  No Relay deployment, transport change or Codex setting change is required.

## 3.0.39 — Mac terminal first-frame and Retina correction

- Correct the custom SwiftTerm backing layer's native redraw policy so local
  and Viewer Mac terminals paint their first frame and ordinary output without
  scrolling or waiting for a synchronized-output boundary.
- Keep the backing layer's pixel scale aligned with its window on attachment
  and screen changes; preserve terminal dimensions, selection, cursor and the
  synchronized-presentation/stable-caret improvements.
- Add native-window lifecycle regressions, including SwiftUI hosting and
  Retina scaling, rather than relying only on forced offscreen layer drawing.
- Mac display-client correction only; no Relay deployment or iOS reinstall
  is required for this issue.

## 3.0.38 — Fullscreen terminal interaction and embedded Agent Browser

- Keep Codex's fullscreen transcript and fixed composer. Correct precise
  trackpad/touch distance for its three-row wheel step; preserve Mac native
  momentum and add bounded, interruptible iOS touch momentum. This does not
  claim pixel-smooth scrolling or remove remote network latency.
- Reuse the Host's existing tmux control connection for ordered raw mouse
  input. Never replay ambiguous writes through the process fallback. Preserve
  live subscribers across Host resynchronization and overlapping subscriptions.
- Pin SwiftTerm's synchronized-presentation and stable-caret fixes on both
  Apple platforms. Restore iOS single-tap cursor placement in mouse-reporting
  TUIs while retaining link, selection, IME and inactive-pane protections.
- Include session-routed embedded Chromium tabs for local Codex instances,
  a shared persistent browser profile, the default bounded Vercel engine and
  the retained CtrlX engine. Include scoped page capabilities and native
  DevTools lifecycle fixes; the existing WebKit browser remains available.
- Add regression coverage and document per-client rollout and remaining
  browser/scrolling limits. Update the Host and display clients for the full
  terminal changes; no Relay redeployment or protocol migration is required.
- This Qcloud package uses the existing Apple Development/private-distribution
  path. Developer ID notarization and distribution archives remain gated.

## 3.0.37 — Mac Codex question expansion and post-IME shortcuts

- Restore Shift+arrow terminal shortcuts after committing or clearing IME
  composition by pinning the tested SwiftTerm fix. Preserve candidate selection
  during composition, ordinary navigation, paste and mouse selection.
- Automatically expand Codex's recognized queued-question footer in the focused
  Mac Host or Viewer pane, only at an empty live composer. Reuse Codex's native
  form; never answer questions or send Return automatically.
- Defer while typing, composing, selecting or browsing history. Serialize the
  opener with keyboard input, validate the live screen on the Host and deduplicate
  queue growth across viewers. Unknown layouts remain manual via Shift+Left.
- Add footer, stale-input, multi-viewer, FIFO, post-IME and isolated tmux PTY
  regression coverage. Update both Macs for remote auto-expansion; no Relay
  redeployment is required, and this release adds no iOS auto-opener.

## 3.0.36 — Codex as the default agent

- Prefer Codex in the shared Mac/iOS directory-session form and Mac agent
  settings. Preserve explicit choices and existing project identities; fall
  back to an available Host agent when Codex is absent.
- Default new session requests and the project-start API to Codex. Send the
  CLI's choice explicitly and add `ctrlx start-project --agent` for overrides.
- Preserve Claude attribution when decoding legacy session requests that
  omitted the agent ID. Add default-selection and launch-API regressions.
- No Relay redeployment or SwiftTerm update is required.

## 3.0.35 — Host directory browsing and path completion

- Browse folders when starting a session on Mac (local or Viewer) and iOS,
  starting at the Host's home directory. Navigate into folders, go Home/Up,
  show hidden folders, or type a path to complete its final component.
- Keep browsing separate from launching: only Start in This Directory creates
  the session, using the existing agent launch and telemetry configuration.
- Perform read-only, one-level lookups on the selected Host over the existing
  encrypted command channel. Bound results by count and bytes; debounce input
  and discard late responses when the path or Host changes.
- Preserve manual entry for older Hosts and show missing-path, permission and
  connection errors without changing terminal state. Add filesystem, request
  ownership, Host-isolation and wire-compatibility regression coverage.
- Update both Host and client for directory browsing. No Relay redeployment
  or SwiftTerm change is needed.

## 3.0.34 — Agent sessions in arbitrary Host directories

- Add New Session → Start in Directory on Mac (local and Viewer) and iOS.
  Enter an existing absolute Host path or ~/… and choose an enabled agent;
  a directory no longer needs to appear in the Projects history first.
- Reuse a shared lightweight form and the existing plugin launch contract,
  including Codex's runtime telemetry arguments and plugin environment.
  Do not edit global agent configuration or intercept manually typed commands.
- Resolve and validate directories on the Host before creating tmux state.
  Explicit agent launches fail clearly when the plugin is unavailable or
  Auto-run is disabled, while existing Projects and New Terminal keep their
  optional auto-run and bare-shell behavior.
- Scope remote agent choices to each Host and preserve shell quoting and
  simple command aliases. Add path, launch, Host-isolation and wire-compatibility
  regressions alongside the existing Codex telemetry tests.
- Update both the launching client and the Host for this workflow. The existing
  Relay remains compatible and does not require redeployment.

## 3.0.33 — Expanded agent commands and iOS Shift shortcuts

- Expand the shared Mac/iOS command panels to 24 Codex and 27 Claude Code
  commands, with independent per-agent allowlists and stable display order.
- Check Claude commands against 2.1.276: add effort, diff, review, goal,
  autocompact, output-style, branch, rename and skill/plugin reload entries;
  remove the retired agents manager and omit duplicate or higher-risk actions.
- Keep one-tap submission, the host-side pause before Return, and existing
  draft, permission, connection and focused-pane protections. Bound the Mac
  command grid with scrolling so the expanded catalog remains accessible.
- Pin the published SwiftTerm extension-keyboard update for iOS: Shift arrows,
  Shift-Tab and Shift-Enter send complete chords without sticky Shift state or
  an extra Return. Keep both always-visible shortcut rows unchanged.
- Add command-catalog, submission-guard and Shift transport/accessory tests.
  New commands depend on the Claude/Codex version running on the actual host;
  the existing Relay protocol and phrase synchronization remain unchanged.

## 3.0.32 — Mac modified arrow-key input

- Send Shift+arrow keys through the shared Mac Host/Viewer terminal input path
  instead of letting AppKit consume them as unsupported selection commands.
- Preserve Shift/Alt/Control arrow modifiers in the existing literal keystroke
  transport, including Codex's Shift+Left shortcut for queued questions.
- Preserve ordinary arrows, Option word movement, Command shortcuts, IME
  composition and mouse selection; pin the tested SwiftTerm fork revision.
- Add native keyboard, wire round-trip and isolated real-tmux regressions for
  both control-mode and process-based input, including conflicting root bindings.
- Update the Mac where keyboard input originates. No tmux configuration change,
  Codex update or Relay redeployment is required for this input-path fix.

## 3.0.31 — Device-level quick phrase sync settings

- Unify Mac and iOS phrase synchronization in Settings → Quick Phrase Sync,
  with one local switch per paired device instead of separate Host/Viewer
  controls. Both devices must allow sharing; neither role has priority.
- Group reciprocal pairings by their trusted public key, not their name.
  Preserve consistent legacy choices and ask for confirmation when old
  connection switches disagree, without silently expanding sharing permission.
- Show actual connection and consent status. Preserve offline merges and
  deletion markers, and explain how phrases propagate through trusted devices.
- Include the iOS quick-action glass overlay improvements: keep the terminal
  and keyboard stationary, toggle panels from their toolbar buttons, and
  match the microphone button's appearance to other toolbar controls.
- Add migration, pairing lifecycle, reciprocal permission-combination and
  four-device convergence regressions. Update both clients for the unified
  settings; the existing Qcloud Relay needs no redeployment.

## 3.0.30 — Shared quick actions and phrase synchronization

- Add Mac toolbar panels for agent commands and saved phrases, targeting the
  focused local or remote pane and reusing its ordered keyboard input queue.
- Share the curated command catalog across iOS and Mac. Phrases remain usable
  in ordinary shells and are saved locally before optional synchronization.
- Add per-pair, bilateral opt-in phrase synchronization over the existing E2EE
  connection, with offline merge, stable IDs, permanent deletion markers,
  bounded snapshots and backward-compatible capability negotiation.
- Preserve existing phrases through v1-to-v2 storage migration. Synchronization
  is disabled by default and never submits commands or changes terminal rendering.
- Include the recent iOS quick-phrase, tap-to-record, paired-quote input and
  compact toolbar improvements. Update both clients for phrase synchronization;
  the existing Qcloud Relay remains compatible and is not redeployed.

## 3.0.29 — Mac completion attention

- Acknowledge completed agent tasks from each displayed terminal pane, covering
  local and remote windows on both sides of a split.
- Observe pane state instead of the local pending total, so remote completions
  and same-count state changes no longer leave task markers or Dock badges stale.
- Preserve unread hidden tabs, background completions, blocking approval/question
  forms, and manual state overrides. Reuse existing Host/Viewer state and badge
  synchronization; no Relay or iOS update is required for this Mac fix.
- Add regression coverage for visibility, activation, host-scoped pane identity,
  repeated acknowledgements, and state changes without a pending-count change.

## 3.0.28 — Mac selection during streaming output

- Keep Mac local selections through incoming text, cursor updates and linefeeds,
  independently of mouse-reporting permission. Do not pause or buffer output
  while selecting; application mouse reporting remains available.
- Invalidate buffer-relative selections on buffer replacement and real grid
  changes, not an unchanged AppKit layout pass. Preserve explicit click, text
  input, paste and shortcut cancellation, including CtrlX's direct input routes.
- Add streaming-drag regressions for both pane positions, Shift selection,
  fragmented control sequences and auto-copy in the shared Mac Host/Viewer view.
- This requires the fixed SwiftTerm dependency on the Mac displaying the pane.
  It does not require a Relay deployment or change iOS gesture policy. The
  reported machine-specific new-pane behavior still needs device acceptance.

## 3.0.27 — Mac terminal mouse selection

- Respect Shift-selection and disabled mouse reporting throughout the shared
  Mac Host/Viewer event path, including drags, scrolling and selection auto-copy.
- Preserve mouse modifiers when an application explicitly captures Shift.
- Recognize valid nine-byte SGR mouse reports near the top-left corner so
  press and release events reach the terminal application intact.
- Add regressions for both pane positions, local selection, application mouse
  input, auto-copy, multi-click selection, links, scrolling and short reports.
- Publish a new Mac package. No Relay redeployment is needed; the original
  report of selection failing only in a newly split pane still needs device
  verification and is not claimed as conclusively resolved.

## 3.0.26 — Focused agent skills and image review

- Reduce the two bundled skill entrypoints from 444 to 131 lines, with
  task-specific references for CLI workflows and sidecar contracts.
- Correct CLI targeting/JSON examples and sidecar permission encodings; ignore
  child-agent completion in the starter template. Add isolated protocol,
  resource-sync, and documentation-size regressions.
- Bump the bundled Claude plugin to 1.3.2 and Codex plugin to 1.1.1 so updated
  skills have distinct cache versions.
- Let iOS users open a pending image to review the compressed content, with
  pinch/double-tap zoom and a separate remove action.
- Publish a new Mac package; the existing 3.0.25 Relay remains compatible and
  does not require redeployment. Image review requires a separate iOS build.

## 3.0.25 — Ordered Relay forwarding

- Preserve wire order across text and binary WebSocket frames with one bounded
  inbound FIFO and one async forwarding worker per connection.
- Keep early frames behind pair/entitlement validation. Discard queued frames
  on close, replacement or overflow; recheck source ownership at the send boundary.
- Add lossless-loopback regressions for both directions, immediate upgrade
  traffic, chunked snapshots and the final SwiftTerm composer/status rows.
- Deploy the Relay first and reconnect viewers for a fresh snapshot. Existing
  3.0.24 Mac/iOS clients remain compatible and do not need rebuilding for this fix.

## 3.0.24 — Native terminal viewport synchronization

- Pin the SwiftTerm fork fix that synchronizes the iOS viewport after native
  size/inset changes, including repeated requests for the current bottom row.
- Present an iOS session's initial tail after its native view is attached and
  laid out, without waiting for another terminal output byte.
- Preserve manual history scrolling, selection, and gesture ownership. Add
  regression coverage for initial presentation and native viewport drift.
- Keep the 3.0.23 Host stream fixes unchanged. The iOS viewport correction
  requires an updated iOS build; installing this Mac package alone cannot
  activate it on an iPhone. No Relay deployment is needed for these changes.

## 3.0.23 — Host terminal stream consistency

- Keep snapshot capture and live output on one control connection per tmux
  session, including concurrent connections and pane reopen operations.
- Capture history, visible cells, and cursor in one tmux command transaction;
  drain late responses after timeouts without shifting subsequent requests.
- Add real-tmux regression coverage for duplicate output and inconsistent
  screen/cursor state. Update the Host Mac running the affected sessions;
  updating only a Viewer or Relay does not activate these fixes.

See [terminal rendering investigation](docs/terminal-rendering-investigation.md)
for reproduced causes and verification scope.

## Major changes

- Rebranded the macOS app, iOS app, CLI, Relay, and documentation as CtrlX.
- Isolated Apple bundle identifiers, App Group, Keychain, local state, sockets,
  environment variables, tmux metadata, update infrastructure, and telemetry
  from Gallager.
- Added explicit build-to-source metadata and Relay source-disclosure endpoints.
- Retained the pre-existing customized terminal, tmux, remote-control, Relay,
  notification, and performance work in the complete Git history.

Detailed implementation and acceptance status live in
[`docs/v3.0.0`](docs/v3.0.0/).

This file records distribution-level changes, not every individual commit.
Consult the Git history and release notes for detailed changes.
