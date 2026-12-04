# Host terminal runtime isolation

Scope: make established Host terminal output, input, subscription and Fit independent of Host MainActor scheduling. Keep one ordered control-mode source for snapshots/live bytes, E2EE, forwarding credits, workspace identities and input ownership checks. UI state is a projection; no second authoritative terminal state.

## Stages

- [x] Extract ordered tmux I/O and snapshot boundaries from MainActor delivery; preserve local subscription correctness with bounded delivery and recovery.
- [x] Move terminal subscription/runtime ownership and command I/O off MainActor. Preserve input gates, target guards, subscription leases and generation invalidation.
- [x] Move connection receive/send/ACK scheduling off MainActor; route terminal commands without a UI round trip. Retain observable UI projections and compatibility paths.
- [x] Acknowledge committed Fit independently of UI refresh/state broadcast; enqueue UI updates without blocking terminal I/O.
- [x] Add debug-only request-stage timing and UI wait measurements, without payload logging.
- [x] Verify actual independent-process behavior while a private Host UI is blocked, plus order/overload/reconnect/legacy regressions. Build affected targets and update owning docs.

## Acceptance

A private Host's MainActor may be blocked for 5–10 seconds while an independent Viewer continues receiving terminal bytes and completes terminal input, subscription and Fit. Measurement must run outside the blocked actor/process. Slow local display must recover through an authoritative snapshot without dropping bytes from other subscriptions. No live user sessions or installed App are test fixtures.

The already implemented terminal ACK pipelining fix is retained as prerequisite. It does not by itself satisfy this plan.

## Implementation

- `TerminalIOActor` owns control-client management, subscriptions, resync barriers and remote batching. `TmuxService` retains observable discovery/UI state; terminal I/O uses a captured dependency wrapper and a locked configuration snapshot. The workflow input gate serializes mutations across executors and keeps its generation check/physical write atomic under a lock.
- `HostTerminalConnection` owns each socket's receive, heartbeat, terminal inbox and send admission. Each socket has a fresh `RelayPeerTransport` actor. Peer epochs, socket identity and coalesced cleanup prevent retired work from reaching a replacement connection. UI commands keep a separate bounded inbox.
- Local rendering waits on its own bounded delivery and feed backlog. Activation follows the initial snapshot; overflow requests a private recovery. A pane-wide reset supersedes private recovery without leaving the local bootstrap gated. UI/discovery dimensions are re-read on the ordered control connection before changing runtime geometry.
- Fit verifies every resulting split's geometry in the guarded tmux command queue, installs the runtime reset boundary and replies before UI refresh. Existing window layout, workspace checks, leases, E2EE, ACK credits and timeout semantics remain.
- Debug Mode enables content-free request stages and runtime-versus-display scheduling measurements. Owning contracts are in `streaming-architecture.md`, `services-reference.md`, `architecture.md` and `monitoring.md`.

## Validation

- `.build-local/terminal-runtime-verified-tests.log`: 169 Host test definitions in 33 suites and 13 shared-client test definitions in two suites pass, including parameterized cases. They cover ordered captures/live output, resync overlap, input guards, workflow claims, leases, two-Viewer fan-out, reconnect/half-open sockets, delayed ACK audio, four-credit terminal forwarding and legacy transport.
- `HostTerminalIsolationTests` launches a separate XCTest Host process, freezes its MainActor for eight seconds, and drives real E2EE WebSockets and private tmux from the parent. New subscription, input echo and Fit complete before the UI resumes, followed by eight interval input/echo checks during the stall. Both v2 and legacy cases pass. All timing runs outside the blocked process; no installed App or live sessions are fixtures.
- `.build-local/terminal-runtime-geometry-final.log`: the strengthened geometry case also suppresses native size-change callbacks, recovers via the ordered readback, then rejects the delayed UI grid without another reset.
- Native Device Installer, Browser and Simulator helper preparation passed using the existing selected CEF SDK; Chromium was not rebuilt. `.build-local/terminal-runtime-macos-verified.log` and `.build-local/terminal-runtime-ios-verified.log`: `CtrlxServer` (arm64) and `Ctrlx` (generic iOS device) Debug workspace builds both pass with signing disabled. No iOS Simulator build or App installation was performed.
- All 48 changed/new Swift files pass SwiftFormat; both brand/technical boundaries, local documentation links and `git diff --check` pass. The exact Swift source hashes, baseline commit and compiler are recorded in `.build-local/terminal-runtime-validated-source-hashes.json` (Swift 6 language mode, Apple Swift 6.4.2).
- After testing, the managed `tests --save-space` preview was inspected and only this worktree's listed compilation caches were removed to make room for platform builds. Test products, downloads and source dependencies remain.

### Review round 1 repairs

1. Questions expansion now shares the terminal-command FIFO with raw/key/paste
   input. It reuses the existing executor and native question/workspace/draft
   checks. The new encrypted WebSocket regression holds a preceding raw write,
   then verifies expansion finishes before the following input, for both legacy
   and v2 transport.
2. Local delivery workers retain their owner until draining finishes, including
   recovery-failure callbacks queued after the subscription is removed. The new
   lifetime regression verifies ten notifications without external owners,
   explicit-stop cancellation and release after completion in both cases.

- `.build-local/terminal-runtime-repair-r1-tests.log`: 45 Host test definitions
  in eight suites and 17 iOS client test definitions in one suite pass, including
  parameterized cases. This includes question eligibility/draft guards, input
  transport, connection lifecycle, bounded local delivery, stream pipelining and
  the independent-process eight-second Host MainActor stall acceptance.
- `.build-local/terminal-runtime-repair-r1-proof/result.log`: independently
  compiled original/repaired production implementations reproduce the original
  ordering bug, then show Questions inspection after the held write completes.
  Failure notification delivery changes from 0/10 to 10/10; the retained-owner
  control remains 1/1.
- The four repair Swift files pass SwiftFormat; brand/technical boundaries and
  `git diff --check` pass. Exact repair source hashes are recorded separately in
  `.build-local/terminal-runtime-repair-r1-source-hashes.json`.
- The first compile stopped for lack of disk space. After inspecting the managed
  preview, this worktree's completed Mac compilation caches were removed; built
  products, source, test caches and evidence were preserved. The rerun passed.
  No App rebuild, installation, real Viewer UI or public-network acceptance was
  performed for these repairs; the earlier platform builds remain prior evidence.

## Limits

This isolates established terminal I/O. Initial handshake, reconnect initiation, discovery, non-terminal UI operations and drawing remain MainActor work. Existing workflow input serialization is preserved; uncertain writes are not retried. Local loopback acceptance is not a public-network latency SLA or physical-device acceptance. No App installation, production Relay access, quota change, publication or commit is part of this change.
