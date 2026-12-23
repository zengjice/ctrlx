import CtrlxNetworking
import Foundation

/// Retries only destinations without a confirmed submission. Run revisions are
/// deliberately independent of notification bookkeeping.
actor AgentWorkflowNotificationDelivery {
    private let store: AgentWorkflowStore
    private let destinations: @Sendable () async -> [String]
    private let send: @Sendable (AgentWorkflowNotification, String) async throws -> Void
    private let now: @Sendable () -> Date
    private var flushing = false

    init(
        store: AgentWorkflowStore,
        destinations: @escaping @Sendable () async -> [String],
        send: @escaping @Sendable (AgentWorkflowNotification, String) async throws -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.destinations = destinations
        self.send = send
        self.now = now
    }

    func flush() async throws {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        let currentDestinations = Set(await destinations())
        let events = try await store.snapshot().notifications?.values.filter { $0.viewedAt == nil }.sorted { $0.createdAt < $1.createdAt } ?? []
        for event in events {
            let deliveries = event.deliveries ?? currentDestinations.sorted().map { .init(destination: $0) }
            try await store.setNotificationDeliveries(eventID: event.id, runID: event.target.runID, deliveries: deliveries)
            for var delivery in deliveries where delivery.submittedAt == nil && currentDestinations.contains(delivery.destination) {
                try Task.checkCancellation()
                let timestamp = now()
                let delay = min(300.0, 10 * pow(2, Double(min(delivery.attempts, 5))))
                if let last = delivery.lastAttemptAt, timestamp.timeIntervalSince(last) < delay {
                    continue
                }
                guard
                    let current = try await store.snapshot().notifications?[event.target.runID],
                    current.id == event.id, current.viewedAt == nil else { break }
                delivery.attempts += 1
                delivery.lastAttemptAt = timestamp
                do {
                    try await send(current, delivery.destination)
                    delivery.submittedAt = timestamp
                    delivery.error = nil
                } catch {
                    if Task.isCancelled {
                        throw error
                    }
                    delivery.error = String(error.localizedDescription.prefix(300))
                }
                try await store.recordNotificationDelivery(eventID: event.id, runID: event.target.runID, delivery: delivery)
            }
        }
    }
}

extension AgentWorkflowStore {
    func suppressesProgressNotifications(agentID: AgentID, runtimeID: String, conversationID: String) throws -> Bool {
        try load().runs.contains { run in
            !run.status.isTerminal && run.instances.contains {
                $0.agentID == agentID && $0.processRuntimeID == runtimeID && $0.conversationID == conversationID
            }
        }
    }

    func acknowledgeNotification(runID: UUID, eventID: UUID, now: Date = Date()) throws {
        var archive = try snapshot()
        guard
            var event = archive.notifications?[runID], event.id == eventID, event.viewedAt == nil,
            event.approvalRequestID == nil, event.action == nil else { return }
        event.viewedAt = now
        archive.notifications?[runID] = event
        try commit(archive)
    }

    struct NotificationContext: Sendable {
        let run: AgentWorkflowRun
        let invocation: AgentWorkflowInvocation
        let instance: AgentWorkflowInstance

        var nodeName: String {
            run.definition.nodes.first { $0.id == invocation.nodeID }?.name ?? instance.displayName
        }

        var target: AgentWorkflowNotificationTarget {
            .init(hostID: instance.hostID, runID: run.id, eventID: run.id)
        }
    }

    func notificationContext(agentID: AgentID, runtimeID: String, conversationID: String) throws -> NotificationContext? {
        for run in try load().runs.reversed() where !run.status.isTerminal {
            for call in run.invocations.reversed() where call.round == run.round && [.writing, .awaitingAcceptance, .uncertain, .running].contains(call.status) {
                guard
                    let instance = run.instance(for: call), instance.agentID == agentID,
                    instance.processRuntimeID == runtimeID, instance.conversationID == conversationID else { continue }
                return NotificationContext(run: run, invocation: call, instance: instance)
            }
        }
        return nil
    }

    struct OpenApproval: Sendable {
        let agentID: AgentID
        let runtimeID: String
        let conversationID: String
        let paneID: String
        let requestID: String
        let detail: String?

        init(
            agentID: AgentID,
            runtimeID: String,
            conversationID: String,
            paneID: String,
            requestID: String,
            detail: String? = nil
        ) {
            self.agentID = agentID
            self.runtimeID = runtimeID
            self.conversationID = conversationID
            self.paneID = paneID
            self.requestID = requestID
            self.detail = detail
        }
    }

    struct ApprovalResolution: Equatable, Sendable {
        let modified: Bool
        let resumedRunIDs: [UUID]
    }

    /// Persist the pause and its actionable alert together. The Agent alert is
    /// replaced by this intent, so approval and automatic pause cannot double-alert.
    func pauseForApproval(context: NotificationContext, requestID: String, body: String, action: NotificationActionContext?) throws -> Bool {
        var archive = try load()
        guard
            let index = archive.runs.firstIndex(where: { $0.id == context.run.id }),
            !archive.runs[index].status.isTerminal,
            let call = archive.runs[index].invocations.first(where: { $0.id == context.invocation.id }),
            [.running, .uncertain, .awaitingAcceptance].contains(call.status),
            archive.runs[index].instance(for: call)?.matchesBinding(context.instance) == true else { return false }
        let current = archive.runs[index]
        if current.invocations.contains(where: { $0.round == current.round && $0.status == .failed }) || archive.pendingFailure(in: current) != nil {
            return true
        }
        guard current.controlRevision == context.run.controlRevision else { return false }
        if archive.notifications?[context.run.id]?.approvalRequestID == requestID {
            return true
        }
        if
            current.status == .paused,
            archive.notifications?[context.run.id]?.approvalRequestID == nil
            || archive.notifications?[context.run.id]?.issue != current.issue
            || current.automaticRetrySuppressed == true
            || current.pendingApproval != nil
            || current.invocations.contains(where: {
                $0.round == current.round
                    && ($0.status == .uncertain || ($0.interruptedTurnID != nil && $0.interruptionResumeRequested != true))
            }) {
            return false
        }
        var execution = try AgentWorkflowExecution(validating: archive.runs[index])
        execution.pause(reason: "\(context.nodeName): approval required. \(String(body.prefix(200)))")
        archive.runs[index] = execution.run
        var event = AgentWorkflowNotification(run: execution.run, hostID: archive.hostID, kind: .attention, hostName: notificationHostName, invocationID: context.invocation.id)
        event.nodeName = context.nodeName
        event.agentID = context.instance.agentID
        event.paneID = context.instance.paneID
        event.action = action
        event.approvalRequestID = requestID
        event.attentionDetail = NotificationCopy.preview(body)
        try commit(archive, notification: event)
        return true
    }

    /// Resumes any run paused solely for an Agent tool/plan approval once that
    /// request is no longer open, or transfers ownership to another branch's
    /// still-open approval in the same run.
    @discardableResult
    func resolveApproval(
        agentID: AgentID,
        runtimeID: String,
        conversationID: String,
        openApprovalRequestID: String?,
        closingRequestIDs: Set<String>? = nil,
        openApprovals: [OpenApproval] = [],
        now: Date = Date()
    ) throws -> ApprovalResolution {
        var archive = try load()
        var resumed: [UUID] = []
        var modified = false
        for index in archive.runs.indices {
            let run = archive.runs[index]
            guard
                run.status == .paused,
                run.pendingApproval == nil,
                run.automaticRetrySuppressed != true,
                now < run.authorizationExpiresAt,
                let event = archive.notifications?[run.id],
                let approvalRequestID = event.approvalRequestID,
                event.issue == run.issue,
                event.agentID == agentID,
                openApprovalRequestID != approvalRequestID,
                closingRequestIDs.map({ $0.contains(approvalRequestID) }) ?? true,
                !openApprovals.contains(where: {
                    $0.agentID == agentID
                        && $0.runtimeID == runtimeID
                        && $0.conversationID == conversationID
                        && $0.requestID == approvalRequestID
                }),
                archive.pendingFailure(in: run) == nil,
                let invocationID = event.invocationID,
                let call = run.invocations.first(where: { $0.id == invocationID }),
                call.round == run.round,
                [.awaitingAcceptance, .running, .succeeded].contains(call.status),
                let instance = run.instance(for: call),
                instance.agentID == agentID,
                instance.processRuntimeID == runtimeID,
                instance.conversationID == conversationID,
                !run.invocations.contains(where: {
                    $0.round == run.round
                        && ($0.status == .failed || $0.status == .uncertain || ($0.interruptedTurnID != nil && $0.interruptionResumeRequested != true))
                }) else { continue }

            if
                let remaining = run.invocations.reversed().compactMap({ otherCall -> (AgentWorkflowInvocation, AgentWorkflowInstance, OpenApproval)? in
                    guard
                        otherCall.round == run.round,
                        [.awaitingAcceptance, .running].contains(otherCall.status),
                        let otherInstance = run.instance(for: otherCall),
                        let open = openApprovals.first(where: {
                            $0.agentID == otherInstance.agentID
                                && $0.runtimeID == otherInstance.processRuntimeID
                                && $0.conversationID == otherInstance.conversationID
                                && (otherInstance.agentID != agentID || $0.requestID != approvalRequestID)
                        }) else { return nil }
                    return (otherCall, otherInstance, open)
                }).first {
                let otherNodeName = run.definition.nodes.first { $0.id == remaining.0.nodeID }?.name ?? remaining.1.displayName
                let trimmedDetail = remaining.2.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let detailBody = trimmedDetail.isEmpty ? "Approval required for \(otherNodeName)." : trimmedDetail
                let reason = trimmedDetail.isEmpty
                    ? "\(otherNodeName): approval required."
                    : "\(otherNodeName): approval required. \(String(trimmedDetail.prefix(200)))"
                var execution = try AgentWorkflowExecution(validating: run)
                execution.pause(reason: reason)
                archive.runs[index] = execution.run
                var reassigned = event
                reassigned.invocationID = remaining.0.id
                reassigned.nodeName = otherNodeName
                reassigned.subtitle = AgentWorkflowNotification.subtitle(
                    run: execution.run,
                    kind: event.kind,
                    hostName: notificationHostName,
                    call: remaining.0,
                    awaitingStepReply: false
                )
                reassigned.issue = execution.run.issue
                reassigned.attentionDetail = NotificationCopy.preview(detailBody)
                reassigned.agentID = remaining.1.agentID
                reassigned.paneID = remaining.2.paneID
                reassigned.approvalRequestID = remaining.2.requestID
                reassigned.action = nil
                archive.notifications?[run.id] = reassigned
                modified = true
                continue
            }

            var execution = try AgentWorkflowExecution(validating: run)
            guard execution.resumeFromApproval(now: now) else { continue }
            archive.runs[index] = execution.run
            modified = true
            if [.running, .finishing].contains(execution.run.status) {
                resumed.append(execution.run.id)
            }
        }
        if modified {
            try commit(archive)
        }
        return .init(modified: modified, resumedRunIDs: resumed)
    }

    func setNotificationDeliveries(eventID: UUID, runID: UUID, deliveries: [AgentWorkflowNotification.Delivery]) throws {
        var archive = try snapshot()
        guard archive.notifications?[runID]?.id == eventID, archive.notifications?[runID]?.deliveries == nil else { return }
        archive.notifications?[runID]?.deliveries = deliveries
        try commit(archive)
    }

    func recordNotificationDelivery(eventID: UUID, runID: UUID, delivery: AgentWorkflowNotification.Delivery) throws {
        var archive = try snapshot()
        guard
            archive.notifications?[runID]?.id == eventID,
            let index = archive.notifications?[runID]?.deliveries?.firstIndex(where: { $0.destination == delivery.destination }) else { return }
        archive.notifications?[runID]?.deliveries?[index] = delivery
        try commit(archive)
    }
}
