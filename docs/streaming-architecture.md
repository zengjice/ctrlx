# Terminal Streaming Architecture

This document describes how terminal data flows from a tmux session on the Mac to both the local Mac mirror view and remote iOS devices. The architecture achieves low-latency mirroring with proper UTF-8 handling, data batching, and end-to-end encryption.

## High-Level Overview

```mermaid
graph TB
    subgraph Mac["Mac (CtrlxServer)"]
        TMUX[tmux session]
        TCC[TmuxControlClient]
        PPR[PipePaneReader<br/>one per pane]
        PSM[PaneStreamManager<br/>delegate + multiplexer]
        TSS[TerminalStreamService]
        DCM[HostTerminalConnections]
        MV[Mac Mirror View<br/>SwiftTerm]
    end

    subgraph Server["External Relay Server"]
        CH[ConnectionHub]
        RS[RelayService]
    end

    subgraph iOS["iOS (Ctrlx)"]
        RC[RelayClient]
        SC[StreamCoordinator]
        TS[TerminalState]
        IV[iOS Terminal View<br/>SwiftTerm]
    end

    TMUX -->|"control mode (-f ignore-size)"| TCC
    TCC -->|"ordered snapshots + live output + events"| PSM
    TMUX -->|"pipe-pane copy"| PPR
    PPR -->|"OSC side effects only"| PSM
    PSM -->|subscriber| MV
    PSM -->|subscriber| TSS
    TSS -->|batched| DCM
    DCM -->|encrypted per device| CH
    CH <--> RS
    CH <-->|WebSocket per pairId| RC
    RC -->|onTerminalStream| SC
    SC --> TS
    TS --> IV
```

## Shared Relay transport (version 2)

Host registration, Viewer registration and the encrypted `peerHello` all advertise
`relayTransportVersion = 2`. Use the binary path only after the Relay and both peers
support it and the local hello has been sent. A missing version keeps the existing
JSON envelope; no minimum App version bump or E2EE downgrade is required. Deploy
Relay first, then clients. A rollback to an older Relay selects the legacy path.
Presence messages carry a Relay socket `connectionID`: registration refreshes keep
it, a replacement socket gets a new ID. Repeated hello/presence must not clear
partial messages, pending reads or a healthy peer's capabilities. Device keys are
also compared; the socket ID does not replace E2EE authentication.

`RelayPeerTransport` encodes each business message, optionally applies bounded LZ4
compression to text/state, encrypts it with the existing per-pair E2EE session, then
splits the binary ciphertext envelope into transport chunks (`16 KiB` by default, or
up to `64 KiB` when Relay, Host and Viewer all advertise `maxRelayTransportChunkBytes`).
The 29-byte `CXR2` header carries a message UUID, offset and total, never plaintext
business metadata. JPEG, AAC and file replies do not get another general-purpose
compression pass. When both peers advertise `supportsBinaryAttachments` in
`peerHello`, `RelayPlaintextCodec` wraps `FileBrowserChunk.data` and file `upload.append`
payloads in the inner `CXP3` binary attachment envelope (17-byte header + JSON metadata
+ raw binary bytes), removing both the outer and inner Base64 expansion (~25% smaller
wire payload and quota charge); older peers automatically stay on `CXP2` JSON. Plaintext
expansion and ciphertext message size remain bounded below/at 1 MiB, respectively.

Each sender's in-flight forwarding window is rate-adapted via optional
`relayTransportConfig` in `HostRegistered` / `ViewerRegistered` (and live
`relayTransportConfig` updates pushed to connected adaptive peers when an account's
rate tier changes): legacy Relays, `<= 2.5 Mbps` accounts, and legacy v2 senders
keep the default **4 × 16 KiB (64 KiB)** window; against a high-rate or open new
Relay, a new sender talking to a legacy v2 receiver (omitting
`maxRelayTransportChunkBytes` in `peerHello`) stays on 16 KiB chunks with up to
**16 × 16 KiB (256 KiB)** in flight; when Relay, Host, and Viewer all support
adaptive transport, higher rates and open Relays scale up to
**32 × 64 KiB (2 MiB)**—strictly below the 8 MiB account ingress budget—with **4
credits permanently reserved** for interactive, terminal and audio frames so bulk
`.file` transfers never starve interaction. The Relay writes each chunk to the current
paired destination, checks that neither socket was replaced, then returns a 29-byte ACK.
The account is paced and charged for **both** chunk and ACK. ACK means a socket write
completed, not that the peer decrypted, rendered or executed the operation. Pings remain
liveness probes, not forwarding progress. RPC deadlines and socket liveness remain
separate: a deliberately low account rate can legitimately delay ACKs, so there is no
fixed per-fragment disconnect timer. Fire-and-forget terminal keys, terminal output
(including bootstrap/reset chunks) and browser audio return after the socket write,
without waiting for one Relay round trip per batch. Fully written messages can pipeline
in socket order while their ACKs still occupy forwarding credits. Snapshot metadata,
content chunks and following live bytes retain their order; a bootstrap-ready response
is enqueued only after those bytes have been written. File and command replies continue
waiting for forwarding feedback. This avoids serial ACK waits delaying later
subscription/resize commands in the Host inbox; it does not cancel a bootstrap already
in progress or change RPC deadlines.

The sender admits at most 256 jobs / 4 MiB plaintext (expanding to 8 MiB total / 6 MiB
bulk when an adaptive window is active), reserving interactive capacity for keyboard,
terminal and audio traffic. Scheduling preserves each terminal, input/write flow, upload
and state sequence, ranks keyboard (0) and terminal/audio (1) above session state and
lightweight Files metadata such as directory listings/info/search (2), ranks bulk file
download/upload chunks and previews lowest (3), and grants the oldest eligible work
every eighth turn so bulk transfers never starve. Unstarted audio older than 500 ms may
be dropped; partial messages and terminal bytes are never dropped. Unstarted cancelled
jobs are removed. Once transmission starts it completes or the connection fails;
cancellation/timeout does not prove a write was not executed. Disposable reads carry a
relative lifetime, measured on Host receipt, allowing an expired reply to be dropped
before transmission without comparing device clocks.

The receiver bounds partial reassembly to eight messages / 4 MiB and business dispatch
to 1,024 queued entries / 4 MiB (expanding to 16 partials / 8 MiB reassembly and 8 MiB
dispatch when an adaptive window is negotiated). Forwarding ACKs are handled outside
that FIFO so a business handler awaiting a send cannot deadlock the receive loop.
Disconnect/replacement clears credits, reassembly, conditional-read and state bases.
Relay admission additionally bounds all queued/active frames of one account to
8 MiB / 4,096 entries across pairings and directions; the existing per-socket bound
still applies. Its shared bounded token-bucket rate limiter (`min(64 KiB, 50 ms × rate)`)
yields between at most 50 ms of prepaid
bandwidth, including legacy envelopes/APNs, so another connection's small message
can progress without waiting for an entire large envelope. This is an account
ceiling, not a guaranteed bandwidth reservation or a global egress shaper.

Session broadcasts share one in-flight snapshot build. Every Viewer retains its
own latest pending snapshot and independent authorization/encryption. Version-2
snapshots can use a smaller authenticated patch containing changed/removed panes
and top-level fields. A mismatched base requests one full snapshot; reconnect also
starts full. Legacy peers always receive full snapshots. Dashboard, chat and
workflow reads keep their existing cursor APIs and use content IDs for unchanged
replies; identical concurrent reads share one request per Host connection, target,
identity and timeout. Cancellation is per consumer. Host authorization still runs
on each actual request. Concurrent-read sharing requires the Relay socket identity;
older Relays retain independent reads. No general-purpose subscription broker is introduced.

See [the audit and implementation evidence](relay-communication-audit.md#11-本轮落地与验收)
and [transport monitoring](monitoring.md#transport-observations).

## Subscription identity during workspace recovery

`StartTerminalStream` and `StopTerminalStream` carry the Viewer's lease UUID.
Hosts advertising `supportsTerminalStreamIdentity` also include that lease in
**every** `TerminalStreamMessage`. Each Viewer's lease is stamped before its
ordered send queue admits the frame. Snapshot metadata and chunks use the same
captured lease even if a replacement starts while transmission is suspended.
Mac and iOS discard frames for an obsolete lease; capable Hosts cannot fall back
to untagged frames. The optional fields preserve old-peer decoding and the
legacy Host path.

Each Mac workbench retains at most eight recently detached remote terminal views
for 60 seconds without further navigation. Their existing subscriptions remain
live, so returning does not request another bootstrap or rebuild SwiftTerm's
buffer. Hidden views cannot receive user input, handle clipboard updates or own
quick actions. Eviction, inactivity expiry and workbench teardown stop their
leases. Reuse requires the same connection object, pair, connection epoch and
verified workspace pane identity, a ready stream, the latest local lease for that
connection/pane and a lease-capable Host. Moving a pane between workbenches cannot
revive its predecessor's cached subscription;
legacy or unready terminals follow the normal teardown path.

A start request also keeps its original workspace pane binding. Guarded capture
checks the server incarnation and persistent pane ID in the same tmux command
batch as history, visible cells and cursor. Bootstrap boundaries and completion
barriers cannot activate a replacement lease. Discovery retires guarded streams
when the actual pane identity changes, including reused runtime numbers.

The control manager reads the actual tmux server identity on each new connection.
Output and dimension callbacks carry that connection's identity; a retired
connection cannot keep publishing callbacks. Readers accept only their own
server's output, including panes which do not yet have recovery UUIDs. A
same-server reconnect gates output behind a new snapshot to recover missed bytes.

Reader creation and replacement share a per-pane operation gate. Fresh starts
resolve the pane's live session route, rather than requiring the old session to
exist. Reader cleanup is pinned to its original server. Each reader has a private
FIFO filename, and queued OSC callbacks include the exact reader instance, so
late cleanup/events cannot affect its replacement. Mac native terminal views
also change lifetime when the server/persistent pane identity changes; view
teardown cancels pending bootstrap and releases any late subscription result.

The remaining signed-App recovery acceptance is tracked in
`v3.0.76/STAGE4_TODO.md`.

## Component Details

### 1. Tmux Data Capture (Mac)

The Mac app has one authoritative terminal-content path: tmux control mode carries both `capture-pane` responses and live `%output`. A separate persistent `pipe-pane` FIFO is scan-only and exists solely to extract OSC side effects such as notifications, titles, clipboard updates, and progress.

```mermaid
sequenceDiagram
    participant T as tmux
    participant TCC as TmuxControlClient
    participant PPR as PipePaneReader
    participant PSM as PaneStreamManager

    TCC->>T: tmux -C attach -t session -f ignore-size
    T-->>TCC: (control mode ready)

    PSM->>PPR: setDelegate(self) + startPipePane()
    Note over PPR: starts in scan-only mode
    PPR->>T: pipe-pane -O "cat > /tmp/fifo"
    PPR->>PPR: Open FIFO for reading

    loop OSC side-effect scan
        T->>PPR: raw bytes via FIFO
        PPR->>PPR: Parse OSC notification/title/clipboard/progress
        PPR->>PSM: side-effect callbacks
    end

    loop Authoritative terminal output
        T->>TCC: %output pane-id octal-escaped-bytes
        TCC->>TCC: Decode + sanitize bytes
        TCC->>PSM: live terminal bytes
    end

    T->>TCC: %layout-change
    TCC->>TCC: Update cached dimensions
    TCC->>PSM: Dimension change callback
```

**Key Files:**
- `CtrlxServerFeature/Services/PipePaneReader.swift`
- `CtrlxServerFeature/Services/TmuxControlClient.swift`
- `CtrlxServerFeature/Services/TmuxService.swift`

**PipePaneReader** is an actor that:
- Manages a per-pane FIFO (`/tmp/ctrlx-pipe-<id>-<reader-uuid>.fifo`) for scan-only OSC parsing. One reader instance per tmux pane lives for the pane's full lifetime
- Reads raw PTY bytes via `pipe-pane -O` piped through the FIFO
- Parses OSC 9/777/9;4/0/2/52 notification, title, clipboard, and progress events without rebuilding terminal data
- Uses AsyncStream + single consumer task for strict FIFO ordering of data chunks
- Forwards only side-effect events through `PipePaneReaderDelegate`; terminal bytes are always discarded

The existing ten-second pane refresh also checks each reader against live tmux
`pane_pipe` state. A detached or failed scanner restarts in place, preserving
subscribers, Viewer leases and control-mode output. This check does not depend
on `FileHandle.readabilityHandler` delivering FIFO EOF, which macOS can omit.
Clipboard events lost while the pipe was down cannot be replayed; new copies
are forwarded after recovery. Cleanup only unlinks the reader's own UUID-named
FIFO. App startup never sweeps other instances' FIFOs; crash leftovers remain
in the system temporary directory for normal temporary-file cleanup.

**TmuxControlClient** is an actor that:
- Maintains a long-lived `tmux -C attach -f ignore-size` process
- Handles individual commands via `sendCommand()` and snapshot transactions via `sendCommandList()`
- Parses event notifications (`%layout-change`, `%session-changed`, `%exit`)
- Decodes and sanitizes `%output` bytes for panes with active subscribers
- Captures history, visible cells and cursor in one non-blocking tmux command list; the boundary callback runs at its last `%end`, before parsing later `%output`
- Completes a command list early on `%error` (tmux skips its remaining commands); timed-out requests retain FIFO tombstones so late responses cannot complete a different request

Already-queued control reads are combined into batches of at most 64 chunks /
64 KiB, without a timer or waiting for more data. A single oversized read is
consumed intact. The parser delivers consecutive live output in one `TerminalIOActor`
hop, up to 64 notifications / 64 KiB (one oversized framed notification remains
intact). Per-pane bytes and cross-pane notification order are preserved.
Command/snapshot responses, control events and alternate-screen exits flush
preceding output first. An incomplete trailing line does not hold back complete
output, and disconnect cancels undelivered batches. Only wakeups are coalesced;
terminal bytes are never dropped and total ingress capacity is unchanged.

`TmuxControlClientManager` coalesces concurrent connection creation per owning session. A stable pane target such as `%7` is **not** a session lookup key: subscription, capture and unsubscribe all use the reader's `sessionName`. An on-demand reader resolves the session from tmux before connecting. This prevents separate snapshot/output connections and leftover enabled sources when a pane is reopened.

When a live Agent Tab moves between rooms, the reader keeps its subscribers,
transfers output and dimension tracking to the destination session, and takes
an ordered snapshot there to cover the handover. Moving the last window can
leave the pane set unchanged. Only a session rename preserves the same session
identity and allows the entire control connection to follow the new name.

### Host scheduling diagnostics

Mac **Settings → General → Diagnostics → Debug Mode** enables content-free
`HostPerformanceMetrics`. Active work emits at most one aggregate report every
10 seconds to the system log (`com.jicezeng.ctrlx`, category `host-performance`).
This uses the system logger directly and does not require `LOG_LEVEL=debug`.
Turning the setting off clears measurements; pending samples from an earlier
enable cycle cannot contaminate a later one. No pane text, titles, paths or
session names are recorded.

- `ingress`: total chunks/bytes waiting in the control connection's input buffer,
  plus their interval maxima. This excludes the batch already being parsed and
  incomplete protocol bytes in the parser. Collection starts when Debug Mode is
  enabled; already-queued chunks are not counted retroactively.
- `controlIngressWait`: time from enqueue to the single consumer taking a chunk.
- `outputRuntimeWait` and `responseRuntimeWait`: scheduling wait before the ordered
  `TerminalIOActor` callback, separated for live bytes and command/snapshot boundaries.
  Live-output counts represent batches, not individual notifications.
- `localDisplayMainActorWait` and `localDisplayCallback`: wait and execution time
  of local AppKit display delivery. These no longer delay the shared terminal source.
- `outputCallback`: synchronous output batch execution time, including local
  subscriber dispatch, separately from actor scheduling wait.
- `windowGrouping` and `sessionGrouping`: cache-miss grouping calls, total and maximum grouping
  durations. Session timing excludes its preceding window grouping to avoid
  counting the same work twice. All timing fields use `count/total us/max us`.

These measurements preserve the ordered delivery and snapshot barriers. Upstream
control ingress retains its existing capacity; remote 16ms batching and its
512KiB resync threshold remain. High local-display wait with low runtime wait
identifies UI pressure without attributing it to Relay pacing. High grouping
totals identify repeated view computation worth reducing.

The same Debug Mode switch also enables system-log `relay-traffic` reports;
see [transport observations](monitoring.md#transport-observations) for category
bytes, send-queue waits, pending sends and command round trips.

### 2. Local Stream Management (Mac)

**PaneStreamManager** owns one scan-only `PipePaneReader` per known pane and multiplexes control-mode terminal output to subscribers. It and `TmuxControlClientManager` and `TerminalStreamService` run on `TerminalIOActor`; their ordered I/O callbacks never wait for AppKit. It conforms to `PipePaneReaderDelegate` only for OSC side effects. UI metadata callbacks are asynchronous MainActor projections.

```mermaid
stateDiagram-v2
    [*] --> outputDisabled: pane discovered
    outputDisabled --> bootstrapping: first subscriber enables %output
    bootstrapping --> live: capture transaction final %end
    live --> resyncing: resize/backpressure requests snapshot
    resyncing --> live: capture transaction final %end + reset
    live --> outputDisabled: last subscriber leaves
```

`subscribe(paneId:target:...)` follows the canonical sequence:

1. Register the subscriber's private bootstrap gate and enable `%output` for the pane.
2. Capture history, saved normal-screen cells, current cells, cursor and alternate-screen state in one command-list transaction through that same session connection.
3. At the transaction's final `%end`, discard pre-boundary bytes already represented by the snapshot.
4. Return `snapshot + post-boundary bytes`, then route subsequent `%output` live.

Snapshots restore the native buffer as well as text. For an already-running
alternate-screen TUI, the bootstrap first rebuilds its saved normal screen and
cursor, then enters the alternate screen and draws the current cells. This lets
late subscribers route TUI scrolling correctly and return to the saved screen
when the app exits. A normal-screen snapshot stays in the normal buffer.
Modes 47/1047 may report an unset saved cursor (`UINT_MAX`); the bootstrap
uses the current cursor in that case, and rendering is bounded by the pane grid.
Because `capture-pane -a` crops a saved grid to the current width, an alternate
screen exit triggers the existing pane-wide ordered resync. The control-output
token framer recognizes the exit even across chunks, without interpreting
escape-like text inside OSC/DCS strings. The resulting snapshot restores tmux's
actual normal screen after a resize before post-boundary output resumes.

When the last subscriber leaves, the manager disables `%output` for that pane. The FIFO remains attached in scan-only mode, so OSC side effects keep flowing for desktop notifications and sidebar UI.

```mermaid
graph LR
    subgraph PaneStreamManager
        R1[PipePaneReader<br/>session:0.1]
        R2[PipePaneReader<br/>session:0.2]
    end

    R1 -->|delegate| PSM[PaneStreamManager]
    R2 -->|delegate| PSM

    PSM --> S1[Mirror Window]
    PSM --> S2[TerminalStreamService]
    PSM --> S3[Mirror Window 2]
    PSM --> S4[TerminalStreamService]
```

**Key Files:**
- `CtrlxServerFeature/Services/PaneStreamManager.swift`
- `CtrlxServerFeature/Services/PipePaneReader.swift`

Subscribers share a single reader. PaneStreamManager uses `TmuxControlClientManager` for commands (capture-pane, pipe-pane attach) and dimension tracking; per-pane state lives in a single `readers: [String: ReaderContext]` dictionary that records the reader, target, dimensions, subscriber set, and latest title.

### 3. Mac Mirror View

The local Mac mirror receives data through `subscribeLocal` and a per-subscription
`LocalPaneStreamDelivery`. It applies initial content before activating delivery.
One worker delivers bytes/geometry/reset events to MainActor, bounded to 128 queued
events and 512KiB of queued bytes (plus the single event being delivered). If local
drawing falls behind, only that subscription pauses and obtains an authoritative
snapshot on the same control connection. Other local/remote subscribers keep
receiving. A global geometry reset supersedes a pending local recovery.
The worker retains delivery through a recovery-failure callback even after its
subscription is removed, then releases it. Explicit stop cancels pending delivery.
The UI bridge checks its subscription lifetime before applying callbacks. Delayed
UI/discovery geometry is verified on the ordered control connection; it cannot
write an old grid back into the runtime or the connected local terminal.

The subscription remains the same ordered terminal stream:

```mermaid
flowchart LR
    PSM[PaneStreamManager] -->|onData| ITV[InteractiveTerminalView]
    ITV --> ST[SwiftTerm]
    ITV -->|onInput| TS[TmuxService.sendKeys]
```

**Key File:** `CtrlxServerFeature/Views/InteractiveTerminalView.swift`

### 4. Remote Streaming (Mac → Server)

**TerminalStreamService** bridges local streams to the viewers that subscribed
to each pane via **HostTerminalConnections**. `ConnectedViewerManager` remains the
observable connection/lifecycle UI projection. For configured production Host
connections, `HostTerminalConnection` owns socket receive, ping/pong, E2EE,
forwarding ACKs and ordered terminal-command dispatch off MainActor.
`RelayPeerTransport` is a socket-scoped actor; admission chains preserve sender
order before crossing its actor boundary. Terminal/audio producers advance on
socket writes while ACKs retain the four in-flight credits.

Established terminal start/stop, raw/key/paste input, Questions expansion,
pane/window selection, cancel and explicit Fit share the ordered terminal inbox
rather than the UI command dispatcher. Questions expansion retains its MainActor
state checks, but waits for preceding input to finish and completes before later
input starts. Other commands use a bounded UI inbox
(1,024 queued events / 4MiB including the current payload); the ordered terminal
inbox is bounded separately (256 queued requests / 4MiB including the current payload). Overflow closes the connection rather
than silently dropping input. Epoch validation rejects queued work from a replaced
peer; disconnect, limits and transport failure stop its subscriptions before UI
callbacks. Existing input gates and workspace/server identity guards still apply.

Fit reads all resulting split dimensions in its guarded tmux command queue and
installs the runtime geometry/resync boundary before replying. UI pane refresh
and session-state broadcast run afterward without delaying the reply. Pane and
window selection run `nonisolated` in the same ordered terminal queue and share
that single post-reply projection worker, running local pane refresh without an
explicit Fit broadcast unless coalesced with a pending Fit. Fit/selection refresh
has a separate worker with one running refresh and one latest pending request;
it never occupies the UI request inbox. Peer suspension clears the pending request
and cancels the worker; a replacement refresh waits for the old worker to finish.
Shared-layout requests retain their ordered UI dispatch, workspace validation and
layout persistence. A Viewer opting into `includeCommittedLayout` receives the
Host-assigned layout/revision in the reply without waiting for the coalesced
full-state broadcast. It adopts that commit before releasing its in-flight edit;
later edits cannot be discarded against a stale snapshot. Requests without this
opt-in and explicit broadcast waiters retain their previous completion semantics.
These acknowledgements do not promise display completion or blindly retry a
timed-out mutation.

Connection establishment, version handshake, reconnect initiation, session discovery
and non-terminal operations still require MainActor. The isolation covers an
established terminal path during Host UI stalls, not an unresponsive OS or stalled
Viewer renderer. There is no wire-format change or Relay deployment requirement.
The unconfigured connection adapter remains for existing standalone callers/tests.

The original stream sequence remains:

```mermaid
sequenceDiagram
    participant PSM as PaneStreamManager
    participant TSS as TerminalStreamService
    participant CVM as HostTerminalConnections
    participant V1 as Subscribed Viewer A
    participant V2 as Unsubscribed Viewer B

    PSM->>TSS: onData (raw bytes)
    TSS->>TSS: Buffer data

    alt Batch ready (8KB or 16ms)
        TSS->>TSS: Create TerminalStreamMessage
        TSS->>CVM: sendTerminalStream(to: subscribers)
        CVM->>V1: sendTerminalStream() (E2EE)
        Note over CVM,V2: no terminal payload for unrelated viewers
    end
```

**Batching Strategy:**
- Maximum wait: 16ms fixed cadence (not trailing debounce)
- Maximum batch size: 8KB
- Prevents network saturation without starving a continuously updating TUI

**Outbound Ordering:** `HostTerminalConnections` installs a per-Viewer admission
tail for every recipient before suspending. Child tasks enqueue after that Viewer's
previous admission, then await the admitted send; scheduling cannot reorder a
second recipient while the first actor is being entered. Encryption and socket
I/O remain asynchronous and independent per Viewer. Epoch checks discard work
from a disconnected/replaced peer. The standalone MainActor adapter retains the
same order through its own admission chain.

**Multi-Viewer Ownership:**
- `TerminalStreamService` tracks an idempotent set of Viewer IDs per pane
- The first Viewer creates the PaneStreamManager subscription
- Additional Viewers reuse that stream and receive a private bootstrap snapshot
- The second-Viewer snapshot boundary is an ordered ingress control event: preceding queued bytes are discarded for that Viewer and following bytes are retained
- Bootstrap data is drained before `StartTerminalStream` returns success
- Live chunks and terminal control events are sent only to ready subscribers; a joining Viewer cannot refresh others or receive pre-initial updates
- `stopStreaming()` removes one owner; the stream stops when the set becomes empty
- System-level cleanups (`stopAllStreams`, `stopStreamsForClosedPanes`) use `force: true`

**Message Types:**
```swift
enum StreamUpdateType {
    case initialState(InitialState)     // Full buffer on stream start
    case dataChunk(DataChunk)           // Incremental updates
    case dimensionChange(DimensionChange) // Terminal resized
    case streamEnd                       // Stream closed
}
```

**Key Files:**
- `CtrlxServerFeature/Services/TerminalStreamService.swift`
- `CtrlxServerFeature/Services/ConnectedViewerManager.swift`
- `CtrlxServerFeature/Services/HostTerminalConnection.swift`

### 5. External Relay Server

The Vapor server routes messages between paired Mac and iOS devices. Each pairing (pairId) represents one Mac-iOS device pair. A Mac can have multiple pairings (one per iOS device), and each pairing has its own WebSocket connection.

```mermaid
flowchart TB
    subgraph WebSocket Connections
        MAC1[Mac Connection<br/>pairId=A]
        MAC2[Mac Connection<br/>pairId=B]
        IOS1[iOS Device A<br/>pairId=A]
        IOS2[iOS Device B<br/>pairId=B]
    end

    subgraph Server Logic
        WC[WebSocketController]
        RS[RelayService]
        CH[ConnectionHub]
    end

    MAC1 <-->|/api/ws?pairId=A&deviceType=mac| WC
    MAC2 <-->|/api/ws?pairId=B&deviceType=mac| WC
    IOS1 <-->|/api/ws?pairId=A&deviceType=ios| WC
    IOS2 <-->|/api/ws?pairId=B&deviceType=ios| WC
    WC <--> RS
    RS <--> CH
```

**ConnectionHub** maintains the connection registry:

```mermaid
graph TB
    subgraph "connections[pairId]"
        subgraph "pair-A (Mac ↔ iOS Device A)"
            M1[mac: Connection]
            I1[ios: Connection]
        end
        subgraph "pair-B (Mac ↔ iOS Device B)"
            M2[mac: Connection]
            I2[ios: Connection]
        end
    end
```

**Message Routing:**

1. Mac's `HostTerminalConnections` admits encrypted terminal data per subscribed Viewer
2. Each `HostTerminalConnection` sends via its own WebSocket (unique pairId)
3. Synchronous WebSocket handlers append text and binary to one bounded `RelayInboundQueue` per connection
4. After pair/entitlement validation, one worker awaits each full `RelayService` forward in FIFO order
5. `ConnectionHub` rechecks source ownership and forwards original ciphertext to the paired Mac/iOS Viewer
6. Server cannot decrypt—true end-to-end encryption

Do not use WebSocketKit's async per-message callback overload here: it starts
independent Tasks and can reorder frames even though WebSocket itself is ordered.
The queue retains a 1 MiB pre-validation limit and bounds live backlog to 1024
frames / 8 MiB, plus one validation event and at most one in-flight frame. Close/replacement discards the
backlog; overflow closes the socket so clients resynchronize instead of continuing
with missing terminal bytes. See the 3.0.25 regression in
[terminal rendering investigation](terminal-rendering-investigation.md).

**Key Files:**

- `CtrlxExternalServerLib/Routes/WebSocketController.swift`
- `CtrlxExternalServerLib/Services/RelayInboundQueue.swift`
- `CtrlxExternalServerLib/Services/RelayService.swift`
- `CtrlxExternalServerLib/Services/ConnectionHub.swift`

### 6. iOS Reception

**RelayClient** receives WebSocket messages and decrypts them:

```mermaid
sequenceDiagram
    participant WS as WebSocket
    participant RC as RelayClient
    participant E2E as E2EE
    participant SC as StreamCoordinator

    WS->>RC: Encrypted message
    RC->>E2E: Decrypt
    E2E-->>RC: TerminalStreamMessage
    RC->>SC: onTerminalStream(message)
```

**Key File:** `CtrlxFeature/Services/RelayClient.swift`

### 7. iOS Display

**StreamCoordinator** manages the streaming session state:

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> starting: startStreaming()
    starting --> streaming: initialState received
    streaming --> streaming: dataChunk/dimensionChange
    streaming --> ended: streamEnd
    ended --> idle: reset
```

**Data flow to terminal:**

```mermaid
flowchart LR
    SC[StreamCoordinator] --> TS[TerminalState]
    TS -->|onData| STV[SwiftTerm]
    TS -->|onResize| STV
```

**Key Files:**
- `CtrlxFeature/Views/LiveTerminalView.swift`
- `CtrlxFeature/Views/TerminalStreamContainerView.swift`

### 8. Connection Liveness & Reconnection

A network switch (Wi-Fi↔Wi-Fi, Wi-Fi↔cellular, VPN toggle) leaves a
`URLSessionWebSocketTask` **half-open**: the old TCP connection is dead but
neither `send()` nor a blocked `receive()` errors promptly. Two mechanisms keep
this from turning into a stuck "green dot but nothing flows" state (issue #642):

**Client-side liveness watchdog** — `ViewerRelayClient` (viewer) and
`ConnectedViewer` (host) run a keep-alive ping loop that now *verifies* a reply.
Each cycle sets an `awaitingPong` flag before sending `.ping`; **any** inbound
frame (the `.pong`, terminal data, session state…) clears it. If the flag is
still set after the pong timeout, the socket is treated as half-open and
`cancel()`led, which makes `receiveMessages()` observe the failure and run the
normal disconnection → exponential-backoff reconnection path exactly once.
Without this, a half-open socket stays `.connected` indefinitely and only
`receive()` erroring (which a network switch does not reliably cause) or an app
restart would recover it.

**Server-side identity-aware unregister** — when a device reconnects it opens a
*new* socket that replaces the old entry in `ConnectionHub` (keyed by
`(pairId, deviceType)`). The old half-open socket's `onClose` can fire
seconds-to-minutes later. `ConnectionHub.unregisterIfCurrent(...)` only removes
the entry (and only then notifies the peer of a disconnect) when the closing
socket is *still the registered one*, so a stale close — or a `send` that fails
on a socket that was concurrently replaced — is a no-op. This prevents a late
close from evicting the live replacement and falsely flipping the peer's
`isViewerConnected`/`isHostConnected` to false. That flag gates
`pushSessionState()` (but not `sendTerminalStream()`), so the bug it caused was
specifically "live terminal keeps streaming, but new-session/new-tab/switch-window
updates never reach the viewer."

> **Server-initiated teardown must notify the peer itself.** `notifyConnection`
> for a disconnect fires from `WebSocketController`'s connection-worker cleanup
> (`onClose` stops that worker). A server-initiated teardown — the E2E `blockDevice` /
> `disconnectDevice` helpers, which close the socket *and* remove the
> `ConnectionHub` entry directly (so `isViewerConnected` / `isHostConnected` flip
> to false immediately) — makes that later `onClose` a deliberate no-op under
> `unregisterIfCurrent`, since the entry is already gone. So those helpers take
> the pair IDs returned by `disconnectAll(deviceType:)` and drive
> `notifyConnection(..., connected: false)` themselves; otherwise a viewer whose
> host was disconnected would never learn to clear its sessions (regression that
> surfaced in the *Host Disconnect Clears Sessions* E2E scenario).

## Complete Data Flow

```mermaid
sequenceDiagram
    participant TMUX as tmux
    participant PPR as PipePaneReader
    participant TCC as TmuxControlClient
    participant PSM as PaneStreamManager
    participant MV as Mac Mirror
    participant TSS as TerminalStreamService
    participant DCM as HostTerminalConnection
    participant SRV as Relay Server
    participant RC as RelayClient
    participant SC as StreamCoordinator
    participant IV as iOS Terminal

    Note over TMUX,IV: Pane Discovery (once per pane)

    PSM->>PPR: setDelegate(self) + startPipePane()
    PPR->>TCC: sendCommand("pipe-pane -O ...")
    TCC->>TMUX: pipe-pane command
    Note over PPR: Reader runs in scan-only mode<br/>OSC events flow but bytes are discarded

    Note over TMUX,IV: First Subscriber on Pane

    RC->>SRV: StartTerminalStream command
    SRV->>DCM: Forward command
    DCM->>TSS: Start stream for pane
    TSS->>PSM: subscribe(paneId)
    PSM->>TCC: enable %output for pane
    PSM->>TCC: sendCommand("capture-pane ...")
    TCC->>TMUX: capture-pane command
    TMUX-->>TCC: capture result + ordered %end
    TCC->>PSM: snapshot boundary callback
    Note over PSM: discard pre-boundary overlap
    PSM-->>TSS: snapshot + post-boundary bytes
    TSS->>DCM: sendTerminalStream(initialState, to: requester)
    DCM->>SRV: Encrypted per device
    SRV->>RC: Forward to iOS
    RC->>SC: onTerminalStream(initialState)
    SC->>IV: feed(content) while hidden
    TSS->>DCM: drain pre-barrier data to requester
    DCM-->>RC: StartTerminalStream success (bootstrap ready)
    SC->>IV: reveal once

    Note over TMUX,IV: Second Device Subscribes

    RC->>SRV: StartTerminalStream (same pane)
    SRV->>DCM: Forward command
    DCM->>TSS: startStreaming() — stream exists
    TSS->>TSS: Add Viewer ID in bootstrapping state
    TSS->>PSM: currentContent(for: paneId)
    PSM->>TCC: capture through same control stream
    TCC->>TSS: ordered snapshot boundary
    TSS->>TSS: enqueue boundary behind preceding bytes
    Note over TSS: ordered consumer discards only this viewer's pre-boundary overlap
    PSM-->>TSS: current terminal content
    TSS->>DCM: sendTerminalStream(initialState, to: requester)
    TSS->>DCM: drain private bootstrap data to requester
    DCM-->>RC: StartTerminalStream success

    Note over TMUX,IV: Live Updates (to ready subscribers only)

    loop Terminal Output
        TMUX->>TCC: %output via control mode
        TCC->>PSM: decoded terminal bytes
        PSM-->>MV: subscriber callback (immediate)
        PSM-->>TSS: subscriber callback
        TSS->>TSS: Buffer (batch)
        TSS->>DCM: sendTerminalStream(dataChunk, to: ready subscribers)
        DCM->>SRV: Encrypted per device
        SRV->>RC: Forward
        RC->>SC: onTerminalStream(dataChunk)
        SC->>IV: feed(data)
    end

    Note over TMUX,IV: Last Subscriber Leaves

    DCM->>TSS: stopStreaming
    TSS->>PSM: unsubscribe
    PSM->>TCC: disable %output for pane
    Note over PPR: FIFO stays attached for OSC side effects
```

## Key Architectural Decisions

| Decision | Rationale |
|----------|-----------|
| **Single ordered terminal source** | Snapshots and live `%output` share one control stream, providing an exact boundary and preventing gaps or duplicated non-idempotent terminal sequences |
| **Scan-only pipe-pane** | Per-pane FIFO parses OSC side effects independently but can never feed terminal content, so it cannot race the authoritative control stream |
| **AsyncStream ordering** | Single consumer task per data source (PipePaneReader, TmuxControlClient, TerminalStreamService) prevents reordering that occurs with unstructured `Task {}` per callback |
| **One persistent OSC reader per pane** | PipePaneReader is created at pane discovery and lives until pane removal; mirror toggling never detaches it, preserving notification/title/progress parsing |
| **Boundary-aware bootstrap** | Per-subscriber gates discard `%output` before the visible capture's `%end`, retain output after it, and publish `snapshot + retained suffix` atomically |
| **Stream manager decoupling** | Streaming works without mirror window open, only needs iOS connection |
| **Data batching (8KB/16ms)** | Bounds latency without saturating the relay |
| **Subscription model** | Multiple consumers (UI + remote) share one stream efficiently |
| **Multi-device ref counting** | Multiple iOS devices watch the same pane without interfering; iOS ignores duplicate `initialState` when already streaming |
| **Per-device E2EE** | Each HostTerminalConnection has its own E2EE session; server cannot decrypt |
| **Session ID validation** | Prevents stale callbacks from old sessions affecting new ones |
| **Fail-closed E2EE** | Refuses to send sensitive data if encryption session not established |
| **Ping/pong liveness watchdog** | Verifies keep-alive pongs so a half-open socket after a network switch is detected and reconnected within one ping cycle instead of staying `.connected` forever (§8) |
| **Identity-aware unregister** | The relay only unregisters a connection when the closing socket is still the registered one, so a stale socket's late close can't evict the reconnected replacement (§8) |

## Key Types Reference

| Type | Location | Purpose |
|------|----------|---------|
| `PipePaneReader` | ServerFeature | Persistent per-pane FIFO scanner for OSC side effects only |
| `PipePaneReaderDelegate` | ServerFeature | `@TerminalIOActor` protocol for receiving OSC side effects from a reader |
| `TmuxControlClient` | ServerFeature | Ordered control connection for commands, snapshots, live output, and events |
| `PaneStreamManager` | ServerFeature | Owns one reader per pane, conforms to `PipePaneReaderDelegate`, multiplexes events to subscribers |
| `TerminalStreamService` | ServerFeature | Batches and sends to remote, ref-counted per device |
| `ConnectedViewerManager` | ServerFeature | Observable multi-Viewer lifecycle/UI coordinator |
| `HostTerminalConnection` | ServerFeature | Background socket/ACK, bounded terminal/UI inboxes and terminal dispatch |
| `LocalPaneStreamDelivery` | ServerFeature | Bounded per-subscriber AppKit projection and local-only recovery |
| `ConnectedViewer` | ServerFeature | Single Viewer handshake, observable state and UI command adapter |
| `ConnectionHub` | ExternalServer | Server-side routing |
| `RelayService` | ExternalServer | Message handling |
| `RelayClient` | Feature (iOS) | iOS WebSocket client |
| `StreamCoordinator` | Feature (iOS) | iOS streaming state |
| `TerminalState` | Feature (iOS) | Bridge to SwiftTerm |
| `TerminalStreamMessage` | Networking | Shared message model |
