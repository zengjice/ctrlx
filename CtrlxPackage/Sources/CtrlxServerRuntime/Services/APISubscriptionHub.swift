#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxCore
    import CtrlxNetworking
    import CtrlxPluginProtocol
    import Darwin
    import Foundation
    import os

    /// Bounded FIFO byte queue between `PaneStreamManager` (`onData` callback) and
    /// `APISocketStreamWriter`. Enforces BOTH maximum frame count and maximum total
    /// buffered bytes and signals `.lagged` immediately on the FIRST dropped chunk so
    /// downstream clients never see contiguous `seq` numbers with silently missing bytes.
    final package class TerminalStreamBuffer: @unchecked Sendable {
        package enum Item: Sendable, Equatable {
            case data(Data)
            case lagged
        }

        private struct State {
            package var frames: [Data] = []
            package var head = 0
            package var bufferedBytes = 0
            package var lagged = false
            package var laggedDelivered = false
            package var finished = false
            package var waiter: CheckedContinuation<Item?, Never>?
        }

        private let maxFrames: Int
        private let maxBytes: Int
        private let state = OSAllocatedUnfairLock(initialState: State())

        package init(
            maxFrames: Int = APISocketStreamWriter.maxBufferedFrames,
            maxBytes: Int = APISocketStreamWriter.maxBufferedBytes
        ) {
            self.maxFrames = max(1, maxFrames)
            self.maxBytes = max(1, maxBytes)
        }

        /// Enqueues a chunk from `onData`. Returns `false` if the buffer overflowed
        /// (`stream_lagged`) or is already closed.
        @discardableResult
        package func push(_ data: Data) -> Bool {
            let waiterToResume: (CheckedContinuation<Item?, Never>, Item)? = state.withLock { s in
                guard !s.finished, !s.lagged else { return nil }
                let activeCount = s.frames.count - s.head
                if activeCount >= maxFrames || s.bufferedBytes + data.count > maxBytes {
                    s.lagged = true
                    s.frames.removeAll(keepingCapacity: false)
                    s.head = 0
                    s.bufferedBytes = 0
                    if let waiter = s.waiter {
                        s.waiter = nil
                        s.laggedDelivered = true
                        s.finished = true
                        return (waiter, .lagged)
                    }
                    return nil
                }
                if let waiter = s.waiter {
                    s.waiter = nil
                    return (waiter, .data(data))
                }
                s.frames.append(data)
                s.bufferedBytes += data.count
                return nil
            }
            if let (waiter, item) = waiterToResume {
                waiter.resume(returning: item)
                return item != .lagged
            }
            return state.withLock { !$0.lagged && !$0.finished }
        }

        package func pop() async -> Item? {
            if let immediate = popImmediate() {
                return immediate
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Item?? = state.withLock { s in
                        if s.lagged, !s.laggedDelivered {
                            s.laggedDelivered = true
                            s.finished = true
                            return .some(.lagged)
                        }
                        if s.head < s.frames.count {
                            let item = s.frames[s.head]
                            s.head += 1
                            s.bufferedBytes -= item.count
                            if s.head >= 64, s.head * 2 >= s.frames.count {
                                s.frames.removeFirst(s.head)
                                s.head = 0
                            }
                            return .some(.data(item))
                        }
                        if s.finished {
                            return .some(nil)
                        }
                        s.waiter = continuation
                        return nil
                    }
                    if let result = immediate {
                        continuation.resume(returning: result)
                    }
                }
            } onCancel: {
                self.finish(dropQueued: true)
            }
        }

        package func finish(dropQueued: Bool = false) {
            let waiter = state.withLock { s -> CheckedContinuation<Item?, Never>? in
                s.finished = true
                if dropQueued {
                    s.frames.removeAll(keepingCapacity: false)
                    s.head = 0
                    s.bufferedBytes = 0
                }
                let w = s.waiter
                s.waiter = nil
                return w
            }
            waiter?.resume(returning: nil)
        }

        private func popImmediate() -> Item?? {
            state.withLock { s in
                if s.lagged, !s.laggedDelivered {
                    s.laggedDelivered = true
                    s.finished = true
                    return .some(.lagged)
                }
                if s.head < s.frames.count {
                    let item = s.frames[s.head]
                    s.head += 1
                    s.bufferedBytes -= item.count
                    if s.head >= 64, s.head * 2 >= s.frames.count {
                        s.frames.removeFirst(s.head)
                        s.head = 0
                    }
                    return .some(.data(item))
                }
                if s.finished {
                    return .some(nil)
                }
                return nil
            }
        }
    }

    /// Bounded upstream queue for `events.subscribe` enforcing the same per-connection
    /// 256-frame / 4 MiB ceiling as `APISocketStreamWriter` (R49).
    /// Idempotent refresh notifications (`workflowChanged`, `periodicTick`) are coalesced
    /// into single booleans; real `agent.*` events obey strict FIFO bounds and flip
    /// immediately to `.lagged` on the first overflow so memory stays strictly bounded.
    final package class EventSignalQueue: @unchecked Sendable {
        package enum Signal: Sendable {
            case agent(APISubscriptionHub.PendingEvent)
            case workflowChanged
            case periodicTick
            case lagged
        }

        private struct Entry {
            package let event: APISubscriptionHub.PendingEvent
            package let estimatedBytes: Int
        }

        private struct State {
            package var events: [Entry] = []
            package var head = 0
            package var bufferedBytes = 0
            package var pendingWorkflowChanged = false
            package var pendingPeriodicTick = false
            package var lagged = false
            package var laggedDelivered = false
            package var finished = false
            package var waiter: CheckedContinuation<Signal?, Never>?
        }

        private let maxFrames: Int
        private let maxBytes: Int
        private let state = OSAllocatedUnfairLock(initialState: State())

        package init(
            maxFrames: Int = APISocketStreamWriter.maxBufferedFrames,
            maxBytes: Int = APISocketStreamWriter.maxBufferedBytes
        ) {
            self.maxFrames = max(1, maxFrames)
            self.maxBytes = max(1, maxBytes)
        }

        private static func estimateBytes(_ event: APISubscriptionHub.PendingEvent) -> Int {
            let encoded = try? JSONEncoder().encode(event.data)
            return event.event.utf8.count + (encoded?.count ?? 128) + 64
        }

        @discardableResult
        package func pushEvent(_ event: APISubscriptionHub.PendingEvent) -> Bool {
            let bytes = Self.estimateBytes(event)
            let waiterToResume: (CheckedContinuation<Signal?, Never>, Signal)? = state.withLock { s in
                guard !s.finished, !s.lagged else { return nil }
                let activeCount = s.events.count - s.head
                if activeCount >= maxFrames || s.bufferedBytes + bytes > maxBytes {
                    s.lagged = true
                    s.events.removeAll(keepingCapacity: false)
                    s.head = 0
                    s.bufferedBytes = 0
                    s.pendingWorkflowChanged = false
                    s.pendingPeriodicTick = false
                    if let waiter = s.waiter {
                        s.waiter = nil
                        s.laggedDelivered = true
                        s.finished = true
                        return (waiter, .lagged)
                    }
                    return nil
                }
                if let waiter = s.waiter {
                    s.waiter = nil
                    return (waiter, .agent(event))
                }
                s.events.append(.init(event: event, estimatedBytes: bytes))
                s.bufferedBytes += bytes
                return nil
            }
            if let (waiter, signal) = waiterToResume {
                waiter.resume(returning: signal)
                if case .lagged = signal {
                    return false
                }
                return true
            }
            return state.withLock { !$0.lagged && !$0.finished }
        }

        package func markWorkflowChanged() {
            let waiter = state.withLock { s -> CheckedContinuation<Signal?, Never>? in
                guard !s.finished, !s.lagged else { return nil }
                if let waiter = s.waiter {
                    s.waiter = nil
                    return waiter
                }
                s.pendingWorkflowChanged = true
                return nil
            }
            waiter?.resume(returning: .workflowChanged)
        }

        package func markPeriodicTick() {
            let waiter = state.withLock { s -> CheckedContinuation<Signal?, Never>? in
                guard !s.finished, !s.lagged else { return nil }
                if let waiter = s.waiter {
                    s.waiter = nil
                    return waiter
                }
                s.pendingPeriodicTick = true
                return nil
            }
            waiter?.resume(returning: .periodicTick)
        }

        package func finish(dropQueued: Bool = false) {
            let waiter = state.withLock { s -> CheckedContinuation<Signal?, Never>? in
                s.finished = true
                if dropQueued {
                    s.events.removeAll(keepingCapacity: false)
                    s.head = 0
                    s.bufferedBytes = 0
                    s.pendingWorkflowChanged = false
                    s.pendingPeriodicTick = false
                }
                let w = s.waiter
                s.waiter = nil
                return w
            }
            waiter?.resume(returning: nil)
        }

        package func pop() async -> Signal? {
            if let immediate = popImmediate() {
                return immediate
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediate: Signal?? = state.withLock { s in
                        if let next = Self.dequeueLocked(&s) {
                            return next
                        }
                        s.waiter = continuation
                        return nil
                    }
                    if let result = immediate {
                        continuation.resume(returning: result)
                    }
                }
            } onCancel: {
                self.finish(dropQueued: true)
            }
        }

        private func popImmediate() -> Signal?? {
            state.withLock { Self.dequeueLocked(&$0) }
        }

        private static func dequeueLocked(_ s: inout State) -> Signal?? {
            if s.lagged, !s.laggedDelivered {
                s.laggedDelivered = true
                s.finished = true
                return .some(.lagged)
            }
            if s.head < s.events.count {
                let entry = s.events[s.head]
                s.head += 1
                s.bufferedBytes -= entry.estimatedBytes
                if s.head >= 64, s.head * 2 >= s.events.count {
                    s.events.removeFirst(s.head)
                    s.head = 0
                }
                return .some(.agent(entry.event))
            }
            if s.pendingWorkflowChanged {
                s.pendingWorkflowChanged = false
                return .some(.workflowChanged)
            }
            if s.pendingPeriodicTick {
                s.pendingPeriodicTick = false
                return .some(.periodicTick)
            }
            if s.finished {
                return .some(nil)
            }
            return nil
        }
    }

    /// Host-side NDJSON streaming dispatcher for `events.subscribe`,
    /// `terminal.stream`, and `plugin.logs.stream`.
    ///
    /// Runs every subscription off the main keyboard receive loop, relies on
    /// `APISocketStreamWriter` and `TerminalStreamBuffer` bounded buffers
    /// (`stream_lagged`), and releases underlying subscriptions immediately
    /// when the client disconnects or lags out.
    package enum APISubscriptionHub {
        package static let supportedTopics: Set = ["agent", "workflow", "rooms", "notes"]

        package static func handle(
            _ request: JSONRPCRequest,
            peer: PluginIngressPeer?,
            writer: APISocketStreamWriter,
            coordinator: AppCoordinator
        ) async {
            _ = peer
            switch request.method {
            case "events.subscribe":
                await handleEventsSubscribe(request, writer: writer, coordinator: coordinator)
            case "terminal.stream":
                await handleTerminalStream(request, writer: writer, coordinator: coordinator)
            case "plugin.logs.stream":
                await handlePluginLogsStream(request, writer: writer, coordinator: coordinator)
            default:
                _ = await writer.sendHandshake(.methodNotFound(id: request.id, request.method))
                await writer.finish(id: request.id, reason: "unsupported_method")
            }
        }

        // MARK: - events.subscribe

        package struct AgentPaneFingerprint: Equatable, Sendable {
            package let pluginID: String?
            package let state: String?
            package let conversationID: String?
            package let openFormRequestID: String?
            package let openFormKind: String?
            package let yoloMode: Bool
            package let permissionMode: String?
            package let windowName: String
            package let sessionName: String
        }

        package struct WorkflowRunFingerprint: Equatable, Sendable {
            package let revision: Int
            package let status: String
            package let round: Int
            package let pendingApprovalID: String?
            package let issue: String?
            package let hasFailedInvocation: Bool
        }

        package struct RoomFingerprint: Equatable, Sendable {
            package let windowCount: Int
            package let paneCount: Int
            package let windowIDs: [String]
            package let paneIDs: [String]
            package let stablePaneIDs: [String]
            package let windowNames: [String]
        }

        package struct PendingEvent: Sendable {
            package let event: String
            package let data: [String: JSONValue]
        }

        package static func computeAgentDiff(
            previous: [String: AgentPaneFingerprint],
            current: [String: AgentPaneFingerprint]
        ) -> [PendingEvent] {
            var events: [PendingEvent] = []
            for paneID in current.keys.sorted() {
                guard let fp = current[paneID] else { continue }
                let prev = previous[paneID]
                if prev != fp {
                    var payload = encodeAgentPayload(paneID: paneID, fp: fp)
                    if prev?.openFormRequestID != fp.openFormRequestID {
                        let formEvent = fp.openFormRequestID != nil ? "agent.form.opened" : "agent.form.closed"
                        payload["previous_form_request_id"] = prev?.openFormRequestID.map(JSONValue.string) ?? .null
                        events.append(.init(event: formEvent, data: payload))
                    } else {
                        events.append(.init(event: "agent.state", data: payload))
                    }
                }
            }
            for removedPane in Set(previous.keys).subtracting(current.keys).sorted() {
                events.append(.init(event: "agent.removed", data: ["pane_id": .string(removedPane)]))
            }
            return events
        }

        package static func captureRoomFingerprints(
            from panes: [PaneInfo],
            roomFilter: String?
        ) -> [String: RoomFingerprint] {
            let grouped = Dictionary(grouping: panes, by: \.sessionName)
            var result: [String: RoomFingerprint] = [:]
            for (sessionName, sessionPanes) in grouped {
                if let roomFilter, !roomFilter.isEmpty, sessionName != roomFilter {
                    continue
                }
                let windows = LocalTmuxWindow.groupPanes(sessionPanes)
                result[sessionName] = RoomFingerprint(
                    windowCount: windows.count,
                    paneCount: sessionPanes.count,
                    windowIDs: windows.map(\.id).sorted(),
                    paneIDs: sessionPanes.map(\.paneId).sorted(),
                    stablePaneIDs: sessionPanes.compactMap { $0.workspaceIdentity?.paneID.uuidString }.sorted(),
                    windowNames: windows.map(\.windowName)
                )
            }
            return result
        }

        private static func handleEventsSubscribe(
            _ request: JSONRPCRequest,
            writer: APISocketStreamWriter,
            coordinator: AppCoordinator
        ) async {
            let p = request.params
            let requestedTopics: Set<String>
            if case let .array(arr) = p["topics"] {
                let names = Set(arr.compactMap(\.stringValue))
                let invalid = names.subtracting(supportedTopics)
                guard invalid.isEmpty, !names.isEmpty else {
                    _ = await writer.sendHandshake(.invalidParams(
                        id: request.id,
                        "Unsupported topic(s). Allowed topics: \(supportedTopics.sorted().joined(separator: ", "))."
                    ))
                    await writer.finish(id: request.id, reason: "invalid_params")
                    return
                }
                requestedTopics = names
            } else {
                requestedTopics = supportedTopics
            }
            let paneFilter = p["pane_id"]?.stringValue
            let roomFilter = p["room"]?.stringValue
            let subscriptionID = UUID().uuidString

            // Register live synchronous listener on MirrorWindowManager BEFORE taking
            // initial snapshot so rapid open->close form transitions within <250ms are never missed,
            // while enforcing the same bounded 256-frame / 4 MiB ceiling upstream (R49).
            let signalQueue = EventSignalQueue()
            var agentListenerID: UUID?
            var lastAgents: [String: AgentPaneFingerprint] = [:]

            if requestedTopics.contains("agent") {
                lastAgents = await MainActor.run {
                    var tracked = Self.extractAgentFingerprints(
                        from: coordinator.windowManager.paneStates,
                        paneFilter: paneFilter,
                        roomFilter: roomFilter
                    )
                    agentListenerID = coordinator.windowManager.addPaneStateChangeListener { paneStates in
                        let next = Self.extractAgentFingerprints(
                            from: paneStates,
                            paneFilter: paneFilter,
                            roomFilter: roomFilter
                        )
                        let diffs = Self.computeAgentDiff(previous: tracked, current: next)
                        tracked = next
                        for item in diffs {
                            if !signalQueue.pushEvent(item) {
                                break
                            }
                        }
                    }
                    return tracked
                }
            }
            defer {
                signalQueue.finish(dropQueued: true)
                if let id = agentListenerID {
                    Task { @MainActor in
                        coordinator.windowManager.removePaneStateChangeListener(id)
                    }
                }
            }

            var lastWorkflows = requestedTopics.contains("workflow") ? await captureWorkflowFingerprints(coordinator: coordinator) : [:]
            var lastRooms = requestedTopics.contains("rooms") ? await captureRoomFingerprints(coordinator: coordinator, roomFilter: roomFilter) : [:]
            var lastNotesRevision: UUID? = requestedTopics.contains("notes")
                ? await coordinator.agentNotes.revision
                : nil

            var initialSnapshot: [String: JSONValue] = [:]
            if requestedTopics.contains("agent") {
                initialSnapshot["agents"] = .object(lastAgents.mapValues(encodeAgentFingerprint))
            }
            if requestedTopics.contains("workflow") {
                initialSnapshot["workflows"] = .object(lastWorkflows.mapValues(encodeWorkflowFingerprint))
            }
            if requestedTopics.contains("rooms") {
                initialSnapshot["rooms"] = .object(lastRooms.mapValues(encodeRoomFingerprint))
            }
            if requestedTopics.contains("notes") {
                initialSnapshot["notes_revision"] = lastNotesRevision.map { .string($0.uuidString) } ?? .null
            }

            let handshake = JSONRPCResponse(
                id: request.id,
                result: [
                    "subscription_id": .string(subscriptionID),
                    "subscribed": .bool(true),
                    "topics": .array(requestedTopics.sorted().map(JSONValue.string)),
                    "snapshot": .object(initialSnapshot),
                ],
                stream: true
            )
            guard await writer.sendHandshake(handshake) else { return }

            let closeTask = Task {
                await writer.waitUntilClosed()
                signalQueue.finish(dropQueued: true)
            }

            let workflowPushTask: Task<Void, Never>? = requestedTopics.contains("workflow") ? Task {
                guard let service = await MainActor.run(body: { coordinator.agentWorkflowService }) else { return }
                let stream = await service.changes()
                for await _ in stream {
                    guard await writer.isOpen, !Task.isCancelled else { break }
                    signalQueue.markWorkflowChanged()
                }
            } : nil

            let periodicTask = Task {
                while await writer.isOpen, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard await writer.isOpen, !Task.isCancelled else { break }
                    signalQueue.markPeriodicTick()
                }
                signalQueue.finish()
            }

            defer {
                closeTask.cancel()
                workflowPushTask?.cancel()
                periodicTask.cancel()
                signalQueue.finish(dropQueued: true)
            }

            var seq: UInt64 = 0
            var ticksSinceHeartbeat = 0
            let formatter = ISO8601DateFormatter()

            func emit(_ item: PendingEvent) async -> Bool {
                guard !Task.isCancelled, await writer.isOpen else { return false }
                seq += 1
                ticksSinceHeartbeat = 0
                return await writer.sendEvent(JSONRPCStreamEvent(
                    id: request.id,
                    event: item.event,
                    seq: seq,
                    ts: formatter.string(from: Date()),
                    data: item.data
                ))
            }

            func emitWorkflowChanges() async -> Bool {
                let current = await captureWorkflowFingerprints(coordinator: coordinator)
                for runID in current.keys.sorted() where lastWorkflows[runID] != current[runID] {
                    guard let fp = current[runID] else { continue }
                    let prev = lastWorkflows[runID]
                    var payload = encodeWorkflowPayload(runID: runID, fp: fp)
                    let eventName: String
                    if fp.pendingApprovalID != nil, prev?.pendingApprovalID != fp.pendingApprovalID {
                        eventName = "workflow.approval.pending"
                    } else {
                        payload["previous_status"] = prev.map { .string($0.status) } ?? .null
                        eventName = "workflow.run.updated"
                    }
                    guard await emit(.init(event: eventName, data: payload)) else {
                        lastWorkflows = current
                        return false
                    }
                }
                lastWorkflows = current
                return true
            }

            while let signal = await signalQueue.pop() {
                guard await writer.isOpen, !Task.isCancelled else { break }
                switch signal {
                case .lagged:
                    await writer.finish(id: request.id, reason: "stream_lagged")
                    return

                case let .agent(item):
                    guard await emit(item) else { return }

                case .workflowChanged:
                    guard await emitWorkflowChanges() else { return }

                case .periodicTick:
                    ticksSinceHeartbeat += 1

                    if requestedTopics.contains("workflow") {
                        guard await emitWorkflowChanges() else { return }
                    }

                    if requestedTopics.contains("rooms") {
                        let current = await captureRoomFingerprints(coordinator: coordinator, roomFilter: roomFilter)
                        for roomName in current.keys.sorted() where lastRooms[roomName] != current[roomName] {
                            guard let fp = current[roomName] else { continue }
                            var payload = encodeRoomPayload(roomName: roomName, fp: fp)
                            payload["action"] = .string(lastRooms[roomName] == nil ? "created" : "updated")
                            guard await emit(.init(event: "room.updated", data: payload)) else { return }
                        }
                        for removed in Set(lastRooms.keys).subtracting(current.keys).sorted() {
                            guard await emit(.init(event: "room.updated", data: ["room": .string(removed), "action": .string("closed")])) else {
                                return
                            }
                        }
                        lastRooms = current
                    }

                    if requestedTopics.contains("notes") {
                        let currentRev = await coordinator.agentNotes.revision
                        if currentRev != lastNotesRevision {
                            lastNotesRevision = currentRev
                            guard await emit(.init(event: "notes.updated", data: ["revision": .string(currentRev.uuidString)])) else {
                                return
                            }
                        }
                    }

                    if ticksSinceHeartbeat >= 80 {
                        guard await emit(.init(event: "heartbeat", data: [:])) else { return }
                    }
                }
            }
        }

        package static func extractAgentFingerprints(
            from paneStates: [String: PaneState],
            paneFilter: String?,
            roomFilter: String?
        ) -> [String: AgentPaneFingerprint] {
            var result: [String: AgentPaneFingerprint] = [:]
            for (paneID, pane) in paneStates {
                if let paneFilter, !paneFilter.isEmpty, paneID != paneFilter {
                    continue
                }
                if let roomFilter, !roomFilter.isEmpty, pane.sessionName != roomFilter {
                    continue
                }
                let open = pane.agentSession?.state.openForm
                result[paneID] = AgentPaneFingerprint(
                    pluginID: pane.agentSession?.pluginID,
                    state: APIPaneInfo.cliStateName(for: pane.agentSession),
                    conversationID: pane.effectiveControlConversationID,
                    openFormRequestID: open?.requestID,
                    openFormKind: open.map { HostDiagnosticsCLI.openFormKind($0.request) },
                    yoloMode: pane.yoloMode,
                    permissionMode: pane.permissionMode,
                    windowName: pane.windowName,
                    sessionName: pane.sessionName
                )
            }
            return result
        }

        /// True only when the run is currently paused on an unrecovered invocation
        /// failure (latest invocation for a node is `.failed` or `.uncertain`).
        /// Excludes transient `Waiting for Agent` while `.running`, normal round-limit
        /// pauses, and historical failures that were later retried and succeeded (R39).
        package static func hasActiveUnrecoveredFailure(in run: AgentWorkflowRun) -> Bool {
            guard run.status == .paused, run.restartRecoveryPending != true else { return false }
            var latestByNode: [UUID: AgentWorkflowInvocation] = [:]
            for inv in run.invocations {
                if let existing = latestByNode[inv.nodeID] {
                    if inv.round > existing.round || (inv.round == existing.round && inv.createdAt >= existing.createdAt) {
                        latestByNode[inv.nodeID] = inv
                    }
                } else {
                    latestByNode[inv.nodeID] = inv
                }
            }
            return latestByNode.values.contains { $0.status == .failed || $0.status == .uncertain }
        }

        private static func captureWorkflowFingerprints(
            coordinator: AppCoordinator
        ) async -> [String: WorkflowRunFingerprint] {
            // Read directly from the workflow archive when available so ALL runs across
            // every page (>40) and active failure status are captured without truncation.
            if let service = await MainActor.run(body: { coordinator.agentWorkflowService }) {
                if let archive = try? await service.snapshot() {
                    var result: [String: WorkflowRunFingerprint] = [:]
                    for run in archive.runs {
                        result[run.id.uuidString] = WorkflowRunFingerprint(
                            revision: run.revision,
                            status: run.status.rawValue,
                            round: run.round,
                            pendingApprovalID: run.pendingApproval?.id.uuidString,
                            issue: run.issue,
                            hasFailedInvocation: Self.hasActiveUnrecoveredFailure(in: run)
                        )
                    }
                    return result
                }
            }
            // Fallback: paginate through all runs pages via `nextOffset`.
            let fetched = try? await WorkflowOperatorCLIService.fetchAllRuns { command, operatorName in
                try await coordinator.handleAgentWorkflowRequest(command, operatorName: operatorName)
            }
            var result: [String: WorkflowRunFingerprint] = [:]
            for run in fetched?.items ?? [] {
                result[run.id.uuidString] = WorkflowRunFingerprint(
                    revision: run.revision,
                    status: run.status.rawValue,
                    round: run.round,
                    pendingApprovalID: run.pendingApprovalID?.uuidString,
                    issue: run.issue,
                    hasFailedInvocation: false
                )
            }
            return result
        }

        private static func captureRoomFingerprints(
            coordinator: AppCoordinator,
            roomFilter: String?
        ) async -> [String: RoomFingerprint] {
            let panes = await MainActor.run { coordinator.tmuxService.panes }
            return captureRoomFingerprints(from: panes, roomFilter: roomFilter)
        }

        private static func encodeAgentFingerprint(_ fp: AgentPaneFingerprint) -> JSONValue {
            .object(encodeAgentPayload(paneID: nil, fp: fp))
        }

        private static func encodeAgentPayload(paneID: String?, fp: AgentPaneFingerprint) -> [String: JSONValue] {
            var dict: [String: JSONValue] = [
                "room": .string(fp.sessionName),
                "window_name": .string(fp.windowName),
                "plugin_id": fp.pluginID.map(JSONValue.string) ?? .null,
                "agent_state": fp.state.map(JSONValue.string) ?? .null,
                "conversation_id": fp.conversationID.map(JSONValue.string) ?? .null,
                "open_form_request_id": fp.openFormRequestID.map(JSONValue.string) ?? .null,
                "open_form_kind": fp.openFormKind.map(JSONValue.string) ?? .null,
                "yolo_mode": .bool(fp.yoloMode),
                "permission_mode": fp.permissionMode.map(JSONValue.string) ?? .null,
            ]
            if let paneID {
                dict["pane_id"] = .string(paneID)
            }
            return dict
        }

        private static func encodeWorkflowFingerprint(_ fp: WorkflowRunFingerprint) -> JSONValue {
            .object(encodeWorkflowPayload(runID: nil, fp: fp))
        }

        private static func encodeWorkflowPayload(runID: String?, fp: WorkflowRunFingerprint) -> [String: JSONValue] {
            var dict: [String: JSONValue] = [
                "revision": .int(fp.revision),
                "status": .string(fp.status),
                "round": .int(fp.round),
                "pending_approval_id": fp.pendingApprovalID.map(JSONValue.string) ?? .null,
                "issue": fp.issue.map(JSONValue.string) ?? .null,
                "has_failed_invocation": .bool(fp.hasFailedInvocation),
            ]
            if let runID {
                dict["run_id"] = .string(runID)
            }
            return dict
        }

        private static func encodeRoomFingerprint(_ fp: RoomFingerprint) -> JSONValue {
            .object(encodeRoomPayload(roomName: nil, fp: fp))
        }

        private static func encodeRoomPayload(roomName: String?, fp: RoomFingerprint) -> [String: JSONValue] {
            var dict: [String: JSONValue] = [
                "window_count": .int(fp.windowCount),
                "pane_count": .int(fp.paneCount),
                "window_ids": .array(fp.windowIDs.map(JSONValue.string)),
                "pane_ids": .array(fp.paneIDs.map(JSONValue.string)),
                "window_names": .array(fp.windowNames.map(JSONValue.string)),
            ]
            if let roomName {
                dict["room"] = .string(roomName)
            }
            return dict
        }

        // MARK: - terminal.stream

        private static func handleTerminalStream(
            _ request: JSONRPCRequest,
            writer: APISocketStreamWriter,
            coordinator: AppCoordinator
        ) async {
            let p = request.params
            let encoding = p["encoding"]?.stringValue ?? "base64"
            guard encoding == "base64" || encoding == "utf8" else {
                _ = await writer.sendHandshake(.invalidParams(id: request.id, "encoding must be 'base64' or 'utf8'."))
                await writer.finish(id: request.id, reason: "invalid_params")
                return
            }
            let includeSnapshot = p["include_snapshot"]?.boolValue ?? true
            let subscriptionID = UUID().uuidString

            let captured: (info: PaneInfo, identity: WorkspacePaneIdentity)
            do {
                captured = try await AppCoordinator.resolvePaneTarget(p["pane_id"]?.stringValue, tmux: coordinator.tmuxService)
            } catch {
                _ = await writer.sendHandshake(.notFound(id: request.id, error.localizedDescription))
                await writer.finish(id: request.id, reason: "not_found")
                return
            }

            // Bounded FIFO buffer signals explicit `.lagged` on the VERY FIRST overflow
            // (frame count or total bytes) so bytes are never silently skipped between seqs.
            let buffer = TerminalStreamBuffer(
                maxFrames: APISocketStreamWriter.maxBufferedFrames,
                maxBytes: APISocketStreamWriter.maxBufferedBytes
            )
            let targetString = "\(captured.info.sessionName):\(captured.info.windowIndex).\(captured.info.paneIndex)"
            let subscription: PaneStreamManager.SubscriptionResult
            do {
                subscription = try await coordinator.paneStreamManager.subscribe(
                    paneId: captured.info.paneId,
                    target: targetString,
                    expectedWorkspacePane: captured.identity,
                    onData: { data in
                        buffer.push(data)
                    }
                )
            } catch {
                buffer.finish()
                _ = await writer.sendHandshake(.internalError(id: request.id, error.localizedDescription))
                await writer.finish(id: request.id, reason: "subscribe_failed")
                return
            }

            var handshakeResult: [String: JSONValue] = [
                "subscription_id": .string(subscriptionID),
                "pane_id": .string(captured.info.paneId),
                "width": .int(subscription.width),
                "height": .int(subscription.height),
                "encoding": .string(encoding),
            ]
            if includeSnapshot {
                if encoding == "utf8" {
                    handshakeResult["snapshot"] = .string(String(decoding: subscription.initialContent, as: UTF8.self))
                } else {
                    handshakeResult["snapshot_base64"] = .string(subscription.initialContent.base64EncodedString())
                }
            }
            guard await writer.sendHandshake(JSONRPCResponse(id: request.id, result: handshakeResult, stream: true)) else {
                buffer.finish()
                await coordinator.paneStreamManager.unsubscribe(subscription.subscriptionId)
                return
            }

            let forwardTask = Task {
                var seq: UInt64 = 0
                let formatter = ISO8601DateFormatter()
                while let item = await buffer.pop() {
                    guard await writer.isOpen, !Task.isCancelled else { break }
                    switch item {
                    case .lagged:
                        await writer.finish(id: request.id, reason: "stream_lagged")
                        return
                    case let .data(chunk):
                        seq += 1
                        let dataDict: [String: JSONValue] = if encoding == "utf8" {
                            ["pane_id": .string(captured.info.paneId), "text": .string(String(decoding: chunk, as: UTF8.self))]
                        } else {
                            ["pane_id": .string(captured.info.paneId), "data_base64": .string(chunk.base64EncodedString())]
                        }
                        let accepted = await writer.sendEvent(JSONRPCStreamEvent(
                            id: request.id,
                            event: "terminal.data",
                            seq: seq,
                            ts: formatter.string(from: Date()),
                            data: dataDict
                        ))
                        if !accepted {
                            return
                        }
                    }
                }
            }

            await writer.waitUntilClosed()
            buffer.finish()
            forwardTask.cancel()
            await coordinator.paneStreamManager.unsubscribe(subscription.subscriptionId)
        }

        // MARK: - plugin.logs.stream

        private static func handlePluginLogsStream(
            _ request: JSONRPCRequest,
            writer: APISocketStreamWriter,
            coordinator: AppCoordinator
        ) async {
            let p = request.params
            guard let pluginID = p["id"]?.stringValue, !pluginID.isEmpty else {
                _ = await writer.sendHandshake(.invalidParams(id: request.id, "id is required."))
                await writer.finish(id: request.id, reason: "invalid_params")
                return
            }
            let tailCount = max(0, p["lines"]?.intValue ?? 50)
            let logInfo: (registered: Bool, logPath: String?) = await MainActor.run {
                let registered = coordinator.pluginRegistry?.isRegistered(pluginID) == true
                return (registered, coordinator.ctrlxPaths?.pluginLogPath(pluginID).path)
            }
            guard logInfo.registered else {
                _ = await writer.sendHandshake(.notFound(id: request.id, "Unknown plugin '\(pluginID)'."))
                await writer.finish(id: request.id, reason: "not_found")
                return
            }
            let logPath = logInfo.logPath ?? ""
            let subscriptionID = UUID().uuidString

            var lastInode: UInt64 = 0
            var offset: UInt64 = 0
            var initialLines: [String] = []

            if !logPath.isEmpty, let initial = readLogFile(path: logPath) {
                lastInode = initial.inode
                offset = UInt64(initial.data.count)
                let all = splitLines(initial.data)
                initialLines = tailCount < all.count ? Array(all.suffix(tailCount)) : all
            }

            let handshake = JSONRPCResponse(
                id: request.id,
                result: [
                    "subscription_id": .string(subscriptionID),
                    "id": .string(pluginID),
                    "log_path": .string(logPath),
                    "lines": .array(initialLines.map(JSONValue.string)),
                ],
                stream: true
            )
            guard await writer.sendHandshake(handshake) else { return }

            let closeTask = Task { await writer.waitUntilClosed() }
            defer { closeTask.cancel() }

            var seq: UInt64 = 0
            var remainder = Data()
            let formatter = ISO8601DateFormatter()

            while await writer.isOpen, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard await writer.isOpen, !logPath.isEmpty else { continue }

                var st = stat()
                guard stat(logPath, &st) == 0 else { continue }
                let inode = st.st_ino
                let size = UInt64(max(0, st.st_size))

                // Detect 5 MB log rotation (inode swap or file truncation).
                if inode != lastInode || size < offset {
                    lastInode = inode
                    offset = 0
                    remainder.removeAll(keepingCapacity: true)
                }
                guard size > offset else { continue }

                guard let handle = FileHandle(forReadingAtPath: logPath) else { continue }
                defer { try? handle.close() }
                try? handle.seek(toOffset: offset)
                let chunk = (try? handle.readToEnd()) ?? Data()
                guard !chunk.isEmpty else { continue }
                offset += UInt64(chunk.count)
                remainder.append(chunk)

                while let nl = remainder.firstIndex(of: 10) {
                    let lineData = remainder.prefix(upTo: nl)
                    remainder.removeSubrange(...nl)
                    let line = String(decoding: lineData, as: UTF8.self)
                    seq += 1
                    let accepted = await writer.sendEvent(JSONRPCStreamEvent(
                        id: request.id,
                        event: "plugin.log",
                        seq: seq,
                        ts: formatter.string(from: Date()),
                        data: ["id": .string(pluginID), "line": .string(line)]
                    ))
                    if !accepted {
                        return
                    }
                }
            }
        }

        private static func readLogFile(path: String) -> (inode: UInt64, data: Data)? {
            var st = stat()
            guard stat(path, &st) == 0, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                return nil
            }
            return (st.st_ino, data)
        }

        private static func splitLines(_ data: Data) -> [String] {
            var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            return lines
        }
    }
#endif
